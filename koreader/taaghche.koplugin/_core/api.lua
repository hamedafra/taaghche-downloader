--[[--
Every HTTP call the plugin makes, and every endpoint it knows.

Transport is LuaSocket, the same one zlibrary.koplugin and KOReader's own
update checker use.  There is deliberately no mirror logic, no cookie jar and no
bot-challenge sniffing: Taaghche is one stable domain set, and the only thing
worth defending against is a stalled connection.

**Two hosts, and the difference matters.**

    gw.taaghche.com     the app API — login, library, order/book.  Needs `session`.
    get.taaghche.com    the site API — search, browse, book details.  Public.

`Accept-Encoding` is left off, and the server answers with plain JSON (verified:
536 KB of `{"book":…` for a details call, no gzip).  That is the whole reason
there is no inflate here — KOReader's `ffi/zlib` only does raw zlib, not gzip,
and asking for identity keeps the transport boring.

**The login path is a gate.**  `POST /v4/auth/login-with-password` mints a
session whose JWT carries `op:"Android"`, and only that session gets a non-empty
`indexData` back from `order/book`.  `POST /v4/site/auth/login-with-password` —
the one the *website* uses, with an identical body — mints `op:"Site"`, and a
Site session gets `indexData:""` forever.  Everything else works on either.
So: `v4/auth/…`, always.

@module taaghche.api
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local JSON = require("json")
local logger = require("_core.log")

local M = {}

--------------------------------------------------------------- constants

M.GW  = "https://gw.taaghche.com"       -- app API, needs a session
M.GET = "https://get.taaghche.com"      -- site API, public
M.IMG = "https://img.taaghche.com"

--- Hardcoded in the site's config module; `/v2/everything` answers the literal
--- `null` without it.
M.TRACKING_DATA = "110160240"

M.APP_HEADERS = {
    ["x-app-name"] = "android-taaghche",
    ["x-app-version"] = "1015",
    ["x-app-version-name"] = "10.1.5",
    ["User-Agent"] = "okhttp/4.11.0",
    ["X-Platform"] = "mobile",
}

--- Login must go through this path, not `/v4/site/auth/…` — see the module note.
M.LOGIN_PATH = "/v4/auth/login-with-password"

--- Browse sorts.  Verified against `/v2/everything` on the list presets.
M.BROWSE_ORDER = {
    [1] = "داغ‌ترین‌ها",
    [2] = "الفبایی",
    [5] = "تازه‌ها",
    [7] = "بیشترین دریافت",
    [8] = "ارزان‌ترین",
    [11] = "گران‌ترین",
}

--- Search sorts, straight from the search response's own `sortOptions`.
M.SEARCH_SORT = {
    [0] = "مرتبط‌ترین", [1] = "پرفروش‌ترین", [2] = "کوتاه‌ترین",
    [3] = "ارزان‌ترین", [4] = "جدیدترین", [5] = "محبوب‌ترین",
}

--------------------------------------------------------------- helpers

--- Percent-encode, keeping the unreserved set.  Matches Python's
--- `urllib.parse.quote(s, safe="")`, which is what the endpoints were tested with.
function M.urlencode(s)
    local out = {}
    for i = 1, #s do
        local c = s:sub(i, i)
        local b = c:byte()
        if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57)
                or b == 45 or b == 46 or b == 95 or b == 126 then
            out[#out + 1] = c
        else
            out[#out + 1] = string.format("%%%02X", b)
        end
    end
    return table.concat(out)
end

--- `socket.url.parse` handles the scheme/host split; we only ever build URLs here.
function M.buildURL(base, path, query)
    local url = base .. path
    if query then
        local parts = {}
        for _, kv in ipairs(query) do parts[#parts + 1] = kv[1] .. "=" .. kv[2] end
        if #parts > 0 then url = url .. "?" .. table.concat(parts, "&") end
    end
    return url
end

local function headers_for(session, extra)
    local h = {}
    for k, v in pairs(M.APP_HEADERS) do h[k] = v end
    if session then h["session"] = session end
    if extra then for k, v in pairs(extra) do h[k] = v end end
    return h
end

--- Case-insensitive presence check; HTTP header names are, and LuaSocket
--- lowercases them all in `adjustheaders` before it looks.
local function has_header(h, name)
    for k in pairs(h) do
        if k:lower() == name then return true end
    end
    return false
end

--------------------------------------------------------------- transport

--- One request.  Returns `{ status, body, headers, error }`; `error` is set when
--- the transfer failed, `status` when the server answered.
--@param options table url, method, body (string), query, session, headers, timeout, sink
function M.request(options)
    local url = options.url
    if options.query then
        local parts = {}
        for _, kv in ipairs(options.query) do parts[#parts + 1] = kv[1] .. "=" .. kv[2] end
        if #parts > 0 then url = url .. "?" .. table.concat(parts, "&") end
    end

    -- A caller that brings its own sink (a download writing to a file) gets no
    -- in-memory copy; everything else collects into a table.
    local body_table = {}
    local sink = options.sink or ltn12.sink.table(body_table)

    local timeout = options.timeout or 30
    socketutil:set_timeout(timeout, timeout * 4)

    local source
    if options.body then source = ltn12.source.string(options.body) end

    -- **Content-Length is not optional here.**  LuaSocket's `http.request` takes
    -- the body as an ltn12 source and cannot know its length, so when neither
    -- content-length nor transfer-encoding is set it does this (`http.lua:287`):
    --
    --     if nreqt.source and not nreqt.headers["content-length"]
    --         and not nreqt.headers["transfer-encoding"] then
    --         nreqt.headers["transfer-encoding"] = "chunked"
    --     end
    --
    -- Taaghche's gateway does not answer a chunked request body: it waits for a
    -- terminator that never comes, the child sits in `http.request` until the
    -- socket timeout, and the UI stays under the loading message.  That was the
    -- login that hung — every screen that POSTs, which is all of them that matter.
    -- It survived every test because the harness's transport ran curl with
    -- `--data-binary` and the Python one used urllib; both set the length.
    if options.body and not has_header(options.headers or {}, "content-length") then
        options.headers = options.headers or headers_for(options.session)
        options.headers["Content-Length"] = tostring(#options.body)
    end

    logger.dbg("api:", options.method or "GET", url)
    local start = socket.gettime()

    local ok, body, code, hdrs, status_line = pcall(http.request, {
        url = url,
        method = options.method or "GET",
        headers = options.headers or headers_for(options.session),
        source = source,
        sink = sink,
        redirect = options.redirect or false,
    })

    socketutil:reset_timeout()
    local elapsed = socket.gettime() - start

    if not ok then
        local msg = tostring(body)
        logger.err("api: request failed after", elapsed, "s —", msg)
        return { error = msg, elapsed = elapsed, url = url }
    end

    -- LuaSocket's `http.request` returns `(nil, err)` on network failure
    -- (timeout, DNS, refused, TLS) without raising; curl stub returns code 0.
    if not body or (type(code) == "number" and code == 0) then
        local msg = (not body and tostring(code or "network error")) or "connection failed"
        logger.err("api: request failed after", elapsed, "s —", msg)
        return { error = msg, elapsed = elapsed, url = url }
    end

    -- Not `options.sink and nil or table.concat(body_table)`: that parses as
    -- `(sink and nil) or concat(...)`, so with a sink it fell through to the
    -- empty table and `text` became "" — a cover that had just written 319588
    -- bytes to disk was logged as `200 0 bytes`, and I spent a round trip
    -- believing it.
    local text
    if not options.sink then
        text = table.concat(body_table)
    end
    local result = {
        status = code,
        body = text,
        headers = hdrs,
        status_line = status_line,
        elapsed = elapsed,
        url = url,
    }
    logger.dbg("api:", code, text and #text or "?", "bytes in", string.format("%.2f", elapsed), "s")
    if code ~= 200 then
        logger.warn("api:", code, url, text and text:sub(1, 300))
    end
    return result
end

--- POST a JSON body, parse the reply.
function M.postJSON(base, path, body, session, timeout)
    local text = JSON.encode(body)
    local h = headers_for(session)
    h["Content-Type"] = "application/json; charset=UTF-8"
    local r = M.request({
        url = base .. path,
        method = "POST",
        headers = h,
        body = text,
        timeout = timeout,
    })
    if r.error then return nil, r.error, r end
    local ok, decoded = pcall(JSON.decode, r.body or "")
    if r.status == 401 then
        local msg = (ok and type(decoded) == "table" and (decoded.message or decoded.errorMessage))
            or "نشست منقضی شده (401)"
        return nil, msg, r
    end
    if not ok or type(decoded) ~= "table" then
        if type(r.status) == "number" and (r.status < 200 or r.status >= 300) then
            return nil, ("HTTP %d from %s"):format(r.status, path), r
        end
        return nil, "bad JSON from " .. path, r
    end
    if type(r.status) == "number" and r.status >= 500 then
        return nil, decoded.message or decoded.errorMessage or ("HTTP %d from %s"):format(r.status, path), r
    end
    return decoded, nil, r
end

--- GET, parse the reply.
function M.getJSON(base, path, query, session, timeout, extra)
    local r = M.request({
        url = base .. path,
        query = query,
        headers = headers_for(session, extra),
        timeout = timeout,
    })
    if r.error then return nil, r.error, r end
    local ok, decoded = pcall(JSON.decode, r.body or "null")
    if r.status == 401 then
        local msg = (ok and type(decoded) == "table" and (decoded.message or decoded.errorMessage))
            or "نشست منقضی شده (401)"
        return nil, msg, r
    end
    if not ok then
        if type(r.status) == "number" and (r.status < 200 or r.status >= 300) then
            return nil, ("HTTP %d from %s"):format(r.status, path), r
        end
        return nil, "bad JSON from " .. path, r
    end
    if decoded == nil then
        if type(r.status) == "number" and (r.status < 200 or r.status >= 300) then
            return nil, ("HTTP %d from %s"):format(r.status, path), r
        end
        -- `/v2/everything` answers the literal `null` when `filters` is not the
        -- whole object, or when trackingData is missing.  Say which.
        return nil, ("empty reply from %s"):format(path), r
    end
    if type(r.status) == "number" and r.status >= 500 then
        local msg = (type(decoded) == "table" and (decoded.message or decoded.errorMessage))
            or ("HTTP %d from %s"):format(r.status, path)
        return nil, msg, r
    end
    return decoded, nil, r
end

--- True when the server rejected the session (HTTP 401).
function M.isUnauthorized(r, o)
    if type(r) == "table" and r.status == 401 then return true end
    if type(o) == "table" and (o.status == 401 or o.statusCode == 401) then return true end
    return false
end

--------------------------------------------------------------- auth

local sha2 = require("ffi/sha2")

--- SHA-1 of the password, as the login body wants it.
---
--- **koreader-base's `ffi/sha2` returns the digest already hex-encoded** — 40
--- characters for SHA-1, 32 for MD5 — where every other Lua SHA library hands
--- back the raw bytes.  So `bin_to_hex(sha1(p))` doubles each ASCII character
--- into two hex digits and sends an 80-character "hash".  The server answers
--- 200 with a 75-byte `{"status":1,"message":"رمز عبور وارد شده صحیح نیست."}`
--- and the user is told their password is wrong.  It was, of the *hash*.
--- Accept both shapes rather than betting on which module is underneath.
function M.sha1hex(s)
    local d = sha2.sha1(s)
    if #d == 40 and d:match("^%x+$") then return d end
    return sha2.bin_to_hex(d)
end

--- Sign in.  **`/v4/auth/…`, not `/v4/site/auth/…`** — a Site session never
--- receives indexData and therefore never decrypts a book.
--@return table|nil session_info, string|nil error
function M.login(contact, password, timeout)
    local body = {
        contact = contact,
        password = M.sha1hex(password),
        plainPassword = password,
    }
    local o, err = M.postJSON(M.GW, M.LOGIN_PATH, body, nil, timeout or 30)
    if not o then return nil, err end
    local info = o.sessionInfo
    if not info or not info.session then
        return nil, (o.message or o.errorMessage or ("login failed (%s)"):format(tostring(o.status)))
    end
    return {
        session = info.session,
        account_id = o.account and o.account.id,
        user = o.user,
        expiration = info.expirationDate,
    }, nil
end

--- Who am I?  Also the cheapest way to find out whether a stored session is still good.
function M.me(session, timeout)
    local o, err = M.postJSON(M.GW, "/v4/profile/me", {}, session, timeout)
    if not o then return nil, err end
    if o.error or o.status == 1 then return nil, o.message or o.errorMessage or "bad session" end
    return o, nil
end

--------------------------------------------------------------- search

--- `GET /v3/search?term=&sort=&offset=`.  Each row already carries everything a
--- list needs — id, title, cover, authors, publisher, rating, price — so a page
--- of results costs one request, not eleven.
function M.search(term, sort, offset, timeout)
    local query = { { "term", M.urlencode(term) } }
    if sort then query[#query + 1] = { "sort", tostring(sort) } end
    if offset then query[#query + 1] = { "offset", tostring(offset) } end
    return M.getJSON(M.GET, "/v3/search", query, nil, timeout or 30)
end

--- The paged/filtered variant: the site just forwards its own query string, so
--- any filter key goes through.  `query` is a list of already-encoded pairs.
function M.searchFilters(query, offset, timeout)
    local q = {}
    for _, kv in ipairs(query or {}) do q[#q + 1] = kv end
    if offset then q[#q + 1] = { "offset", tostring(offset) } end
    return M.getJSON(M.GET, "/v3/search/filters", q, nil, timeout or 30)
end

--------------------------------------------------------------- browse

--- Filter type enum, from the site's `vA` map.  The URL key on a `/filter?...`
--- page is `filter-<name>`.
M.FILTER_TYPE = {
    category = 1, author = 2, publisher = 3, label = 4, query = 5, price = 6,
    suggested = 7, related = 8, custom = 9, quicklink = 10, owner = 11,
    hasdiscussion = 12, textbook = 13, audiobook = 14, exclusiveEdition = 15,
    newsletter = 16, subscriptionAccess = 17, availableInBazaar = 18, epub = 19,
    collection = 20, bookType = 21, off = 22, hasPhysicalBook = 23,
    hasElectronicEdition = 24, productClass = 26, recommender = 30,
    goldoonBox = 31, wishlist = 32, pack = 40, target = 50, bookSuggestion = 60,
    smartBox = 70, navaar = 80, offtype = 90, followed = 100, company = 110,
}

--- The four screens the plugin offers.  `slug` pages take a numeric offset and
--- answer `boxes[]`; `list` pages answer `bookList.books[]`.
M.BROWSE_PRESETS = {
    { key = "new",      title = "کتاب‌های تازه",
      filters = { slug = "landing/کتاب-های-تازه" } },
    { key = "ebook",    title = "کتاب‌های الکترونیکی",
      filters = { list = { { type = 21, value = 0 }, { type = 50, value = 0 } } } },
    { key = "infinity", title = "بی‌نهایت به پیشنهاد سردبیر",
      filters = { list = { { type = 20, value = 7769 }, { type = 50, value = 2 } } } },
    { key = "free",     title = "کتاب‌های رایگان",
      filters = { slug = "category/کتاب-رایگان" } },
}

--- `GET /v2/everything`.  Two things are mandatory and neither is obvious:
---   1. `trackingData` — omit it and the API answers the literal `null`;
---   2. `filters` must be the **whole** object `{"list":[…],"slug":…}`, not the
---      bare list.
--@param filters table the filters object
--@param offset string the `nextOffset` from the previous page
--@param order number|nil one of M.BROWSE_ORDER
function M.browse(filters, offset, order, timeout)
    local fj = JSON.encode(filters)
    local query = {
        { "filters", M.urlencode(fj) },
        { "offset", offset or "0-0-16-16" },
        { "trackingData", M.TRACKING_DATA },
    }
    if order then query[#query + 1] = { "order", tostring(order) } end
    return M.getJSON(M.GET, "/v2/everything", query, nil, timeout or 40)
end

--- `GET /v2/categories` — the full category & subcategory tree (`categories[]`).
function M.categories(timeout)
    return M.getJSON(M.GET, "/v2/categories", nil, nil, timeout or 20)
end

--------------------------------------------------------------- book details

--- `GET /v2/book/<id>` — the whole PDP: book{}, comments, quotes, relatedBooks.
--- ~536 KB uncompressed, so the caller caches it; `book.files[].size` is the
--- **plaintext** size of each rendition and `type` 3 is the epub we decrypt,
--- which makes it a free integrity check after decoding.
function M.bookDetails(id, timeout)
    return M.getJSON(M.GET, "/v2/book/" .. tostring(id), nil, nil, timeout or 60)
end

function M.coverURL(id, audio)
    return ("%s/%sCover/%s.jpg"):format(M.IMG, audio and "audio" or "front", tostring(id))
end

--------------------------------------------------------------- library

--- «کتاب‌های من» is one endpoint and four tabs, and the tabs are not four values
--- of one field.  The site's own bundle (`pages/mylibrary-*.js`) posts
---
---     { start, size, type, bookmarked, borrowed }
---
--- and the four tabs are:
---
---     کتاب الکترونیکی      type = "text"
---     کتاب صوتی            type = "audio"
---     نشان‌شده‌ها          bookmarked = true
---     اشتراک بی‌نهایت       borrowed  = true
---
--- `type` is a **string**, not the number this used to send, and `bookmarked` and
--- `borrowed` are separate booleans.  With `type = 0` and neither flag, the
--- endpoint answers with nothing at all — which is why a library that had books
--- looked empty.  Verified live: `borrowed` answered 4 books for the test account
--- where the other three tabs answered 0.
M.MYLIB_TABS = {
    { key = "text",          title = "کتاب الکترونیکی",
      type = "text",  bookmarked = false, borrowed = false },
    { key = "audio",         title = "کتاب صوتی",
      type = "audio", bookmarked = false, borrowed = false },
    { key = "bookmarks",     title = "نشان‌شده‌ها",
      type = nil,     bookmarked = true,  borrowed = false },
    { key = "subscriptions", title = "اشتراک بی‌نهایت",
      type = nil,     bookmarked = false, borrowed = true  },
}

--- The site's own page size: it asks for 24 and treats a full page as "there is
--- more".  Anything else and `hasMore` is a guess.
M.MYLIB_PAGE = 24

--- `POST /mybook/PostSslService.svc/v2/GetMyLibrary` — ids and status only, no
--- titles.  `M.bookList` turns those ids into books.
--@param tab table one of M.MYLIB_TABS
function M.myLibrary(session, start, size, tab, timeout)
    tab = tab or M.MYLIB_TABS[1]
    local body = {
        start = start or 0,
        size = size or M.MYLIB_PAGE,
        type = tab.type,
        bookmarked = tab.bookmarked,
        borrowed = tab.borrowed,
    }
    return M.postJSON(M.GW, "/mybook/PostSslService.svc/v2/GetMyLibrary", body, session, timeout or 40)
end

--- `POST /v2/book/list` on the **site** base, with a bare JSON array of ids —
--- `[21447, 339631]`, not `{"bookIds": …}`, which answers 400 with a Jackson
--- deserialization error.  The reply is the same full book object
--- `/v2/book/<id>` returns, description and `files[]` included, and it needs no
--- session: one request for a whole page of the library, where the details cache
--- would have been one heavy call per book.
function M.bookList(ids, timeout)
    return M.postJSON(M.GET, "/v2/book/list", ids or {}, nil, timeout or 40)
end

--------------------------------------------------------------- order

--- The three things `order/book` can be asked for.  Not a guess: the app's own
--- request model, `qg4`, declares exactly these three
--- (`PreviewBook = 0, FullBook = 1, Borrow = 2`), and `u34.e()` picks between
--- them from `BookWrapper.isSubscriptionAvailable()`.  They are also exactly the
--- three buttons Taaghche's book page offers.
M.ORDER = {
    PREVIEW = 0,   -- خواندن نمونه‌ی رایگان
    FULL = 1,      -- خرید دائمی کتاب
    BORROW = 2,    -- دریافت رایگان از بی‌نهایت
}

--- `POST /mybook/v2/order/book` — the one call that produces a download.
--@param order_type number one of M.ORDER
--@return table { download_url, index_data, key, file_path, type } | nil, error
function M.orderBook(session, book_id, order_type, timeout)
    local body = {
        bookId = book_id,
        foreign = false,
        fromHiddenShelf = false,
        refId = "Library",
        suppressIab = false,
        themeId = 2,
        type = order_type or M.ORDER.BORROW,
        session = "",
    }
    local o, err, r = M.postJSON(M.GW, "/mybook/v2/order/book", body, session, timeout or 40)
    if not o then return nil, err, r end
    if o.error or o.status == 1 then
        return nil, o.message or o.errorMessage or ("order failed (%s)"):format(tostring(o.status)), r
    end

    -- indexData rides in the status-14 systemNotification's additionalData.
    local index_data = ""
    for _, n in ipairs(o.systemNotifications or {}) do
        local ad = n.additionalData
        if type(ad) == "string" and ad:sub(1, 1) == "{" then
            local ok, parsed = pcall(JSON.decode, ad)
            if ok and type(parsed) == "table" and parsed.indexData ~= nil then
                index_data = parsed.indexData or ""
                break
            end
        end
    end

    return {
        id = o.id,
        download_url = o.downloadUrl,
        file_path = o.filePath,
        -- **Not the container key.**  It base64-decodes to 16 bytes which,
        -- decrypted with `build.t["!!"]`, give the file's id as a zero-padded
        -- decimal — the same id `files[].id` carries.  Verified against 21447:
        -- `0000000000205971`, and `files[]` has `{id = 205971, type = 3}`.
        key = o.key,
        -- What a Full order answers with when the account does not own the book:
        -- no downloadUrl, no indexData, just this.  There is nothing to fetch.
        payment_url = o.paymentUrl,
        type = o.type,               -- 3 = epub, 1 = pdf, 4 = the sample
        order_type = order_type or M.ORDER.BORROW,
        is_subscription = o.isSubscription,
        position = o.lastReadingPosition,
        index_data = index_data,
    }, nil
end

--------------------------------------------------------------- download

--- Stream `downloadUrl` into `path`.  No session is sent: the URL is pre-signed
--- on SeaweedFS, and `tq_pull.py` fetches it anonymously.
--@return table { bytes, error }
function M.downloadTo(url, path, timeout)
    local f, err = io.open(path, "wb")
    if not f then return { error = "cannot open " .. path .. ": " .. tostring(err) } end
    local bytes = 0
    local sink = function(chunk)
        if chunk and chunk ~= "" then
            bytes = bytes + #chunk
            f:write(chunk)
        end
        return 1
    end
    local r = M.request({
        url = url,
        method = "GET",
        headers = { ["User-Agent"] = M.APP_HEADERS["User-Agent"] },
        sink = sink,
        timeout = timeout or 300,
    })
    f:close()
    if r.error then
        os.remove(path)
        return { error = r.error, bytes = bytes }
    end
    if type(r.status) ~= "number" or r.status < 200 or r.status >= 300 then
        os.remove(path)
        return { error = "HTTP " .. tostring(r.status), bytes = bytes, status = r.status }
    end
    return { bytes = bytes, status = r.status }
end

return M