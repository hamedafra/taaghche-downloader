--[[--
Getting a book onto the device.

The whole chain, in the order it happens:

    1. POST /mybook/v2/order/book        (session — must be an **Android** one)
         → downloadUrl, filePath, key, type, and indexData in the status-14
           systemNotification
    2. indexData → record → keystr       (pure Lua or libcrypto; see _core/crypto)
    3. GET  downloadUrl → <target>.tmp   (pre-signed URL, no auth)
    4. AES-128-ECB + PKCS#7 — the wire form, no ChaCha pass (see _core.crypto)
    5. write <target>, drop <target>.tmp

Steps 1–4 run in a **forked child** so the UI keeps painting and a tap can
cancel; the child writes to a file we already know the name of, so the parent
watches that file for progress instead of driving a callback it cannot reach.

**The size check is free.**  `book.files[]` from the details endpoint lists every
rendition with its *plaintext* size, and `type` 3 is the epub.  When we have the
details, the decoded byte count is compared against it before the temp file is
renamed over anything.

@module taaghche.download
]]

local Api = require("_core.api")
local Config = require("_core.config")
local Store = require("_core.store")
local Epub = require("_core.epub")
local Async = require("_core.async")
local tq = require("_core.crypto.taaghche")
local backend = require("_core.crypto.backend")
local logger = require("_core.log")
local util = require("util")
local lfs = require("libs/libkoreader-lfs")

local UIManager = require("ui/uimanager")
local ReaderUI = require("apps/reader/readerui")
local Device = require("device")

local M = {}

M.TEMP_SUFFIX = ".downloading"

--- `type` in the order reply: 3 = the epub we ChaCha+AES, 1 = the pdf.
local EXT = { [3] = "epub", [1] = "pdf" }

local function mkdir(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    local ok, err, code = lfs.mkdir(path)
    if not ok and code ~= "file exists" then
        return false, err
    end
    return true
end

--- "Title - Author.epub", made to survive a FAT32 partition.
function M.filename(item, ext)
    local proposed = ("%s - %s.%s"):format(
        util.trim(item.title or "Unknown Title"),
        util.trim(item.author or ""),
        ext)
    -- 240 - the temp suffix, because the temp file is what gets opened first
    return util.getSafeFilename(proposed:gsub("%s*%- %s*$", ""), nil, 240 - #M.TEMP_SUFFIX)
end

--- The cover for an epub, from the cache or from the network.  Runs in the child,
--- so a blocking fetch here is the right thing and not a stall.
local function fetchCoverImage(item)
    local id = item.id
    if not id then return nil end
    local path = Store.getCachedCover(id)
    if path then
        local f = io.open(path, "rb")
        if f then
            local data = f:read("a")
            f:close()
            return data
        end
    end
    local url = item.cover
    if not url or url == "" then return nil end
    local tmp = path or (Config.COVER_DIR .. "/" .. tostring(id) .. ".jpg")
    local r = Api.downloadTo(url, tmp, 60)
    if r.error or not r.bytes or r.bytes == 0 then
        os.remove(tmp)
        return nil
    end
    local f = io.open(tmp, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end

--- Add it, and say what happened.  Never an error: the download has already
--- written a good file.
local function addCover(target, item, opts)
    local image = fetchCoverImage(item)
    if not image then return "no cover to add" end
    local ok, err = Epub.addCover(target, image, item.title)
    if ok then return "added" end
    logger.warn("download: cover not added —", tostring(err))
    return "failed: " .. tostring(err)
end

--- The part that blocks: order, decrypt, write.  Runs in the child.
--@param opts table { order_type, files, want_type }
local function fetchAndDecrypt(item, target, opts)
    opts = opts or {}
    local session = Config.getSession()
    if not session then
        return { error = "وارد نشده‌اید" }
    end

    local order, err, resp = Api.orderBook(session, item.id, opts.order_type, 120)
    if not order then
        if Api.isUnauthorized(resp) then
            return { error = err or "نشست منقضی شده", auth_expired = true }
        end
        return { error = "order/book: " .. tostring(err) }
    end
    if not order.download_url then
        -- A Full order for a book the account does not own answers with a
        -- payment URL and nothing else — there is no file to fetch.  Carried
        -- alongside the error so the UI can offer the link instead of swallowing
        -- it as a failure.
        return {
            error = "order/book دانلودی نداشت",
            payment_url = order.payment_url,
            order_type = order.order_type,
        }
    end

    local preview = (order.order_type == Api.ORDER.PREVIEW)
    local ext = EXT[order.type] or "epub"
    local tmp = target .. M.TEMP_SUFFIX
    -- Adjust final target extension to match what the server actually returned
    -- (e.g. a PDF rendition when `item.has_epub` wasn't set or epub was absent).
    if target:match("%.[^/%.]+$") ~= ("." .. ext) then
        target = target:gsub("%.[^/%.]+$", "." .. ext)
    end

    -- 2. indexData → keystr, before spending the bandwidth
    local keystr
    if order.index_data and order.index_data ~= "" then
        local record = tq.record_from_blob(order.index_data)
        if not record then
            return { error = "indexData غیرقابل‌دیکود (" .. #order.index_data .. " کاراکتر)" }
        end
        local key_err
        keystr, key_err = tq.keystr_from_record(record)
        if not keystr then
            return { error = "استخراج کلید ناموفق: " .. tostring(key_err) }
        end
        logger.dbg("download: keystr", tq.hex(keystr))
    elseif not preview then
        -- Always means the same thing: the session was minted by
        -- /v4/site/auth/… instead of /v4/auth/….  A *sample* is allowed through
        -- without one — those are not always sealed — and the sniff in step 4 is
        -- what actually decides.
        return { error = "indexData خالی است — سشن Site است، نه Android. "
                        .. "یک بار از منو «ورود» بزنید تا از مسیر درست لاگین شود." }
    end

    -- 3. the container
    logger.dbg("download: fetching", order.download_url:sub(1, 80))
    local r = Api.downloadTo(order.download_url, tmp, 600)
    if r.error then
        return { error = "دانلود: " .. tostring(r.error) }
    end
    local container = r.bytes
    logger.dbg("download: container", container, "bytes")

    -- 4. decrypt.  No ctype: `decode_container` tries the wire form first, which
    -- is what step 3 fetched, and falls back to the app-cache form if a future
    -- server ever starts sending that instead.
    local f = io.open(tmp, "rb")
    if not f then return { error = "خطا در باز کردن " .. tmp } end
    local data = f:read("a")
    f:close()

    -- **Sniff before decoding.**  A sealed container is opaque bytes; a plaintext
    -- epub opens with the zip local-file header and a PDF opens with `%PDF-`.
    -- Guessing from the order type would be wrong for a sample the server hands
    -- over unencrypted, and passing sealed bytes through when `keystr` is nil
    -- would write ciphertext to disk as a book.
    local is_plain = (data:sub(1, 4) == "PK\x03\x04") or (data:sub(1, 5) == "%PDF-")
    local plain, derr
    if is_plain then
        logger.dbg("download: plaintext — nothing to decrypt")
        plain = data
    elseif not keystr then
        os.remove(tmp)
        return { error = "فایل رمزنگاری شده است و کلید رمزگشایی دریافت نشد." }
    else
        plain, derr = tq.decode_container(data, keystr)
        if not plain then
            os.remove(tmp)
            return { error = "دیکود: " .. tostring(derr) }
        end
    end

    -- 5. the free integrity check.  The rendition to check against comes from the
    -- button that was pressed (the dialog knows which file it asked for); without
    -- it, fall back to the epub/pdf the reply named.
    local expected
    local files = opts.files or (item.raw and item.raw.files)
    if files then
        local want_type = opts.want_type
        if not want_type then
            want_type = (ext == "pdf") and 1 or 3
        end
        for _, fe in ipairs(files) do
            if fe.type == want_type then expected = fe.size end
        end
    end
    if expected and expected > 0 and #plain ~= expected then
        os.remove(tmp)
        return { error = string.format("اندازه‌ی plaintext %d بایت است، انتظار %d می‌رفت",
                                       #plain, expected) }
    end

    local out = io.open(target, "wb")
    if not out then
        os.remove(tmp)
        return { error = "خطا در نوشتن " .. target }
    end
    out:write(plain)
    out:close()
    os.remove(tmp)

    -- 6. the cover, inside the book.  Last, and after the file is whole: a book
    -- whose cover cannot be added is still the book.  `Epub.addCover` writes to a
    -- temp and renames, so it cannot leave half an archive behind either.
    local cover_note
    if ext == "epub" and not opts.no_cover then
        cover_note = addCover(target, item, opts)
    end

    return { path = target, bytes = #plain, ext = ext, container = container,
             cover = cover_note }
end


--------------------------------------------------------------- the UI half

--- Progress while the child writes the temp file.
---
--- The child owns the socket, so it cannot drive the dialog.  It does not need
--- to: it is already writing to a file whose name we know, and the dismissable
--- run **yields** while it waits, so UIManager is live to watch that file.  Not
--- through Trapper's pipe — any byte readable there is taken as the child's final
--- result, which would corrupt it and re-block the parent until the child exits.
---
--- `ProgressbarDialog` is KOReader 2025.08+; older builds get a plain message and
--- no bar, which is what zlibrary does with the same guard.
--@return function|nil  the stopper
local function watchProgress(tmp, total, title)
    if not (type(total) == "number" and total > 0) then return nil end

    local ProgressbarDialog
    local ok = pcall(function() ProgressbarDialog = require("ui/widget/progressbardialog") end)
    if not ok or not ProgressbarDialog then
        M.errorMessage(title)
        return nil
    end

    local dialog = ProgressbarDialog:new{
        title = title,
        progress_max = total,
        refresh_time_seconds = 1,
    }
    if dialog.progress_bar then
        dialog.progress_bar.fillcolor = require("ffi/blitbuffer").COLOR_BLACK
    end
    dialog:show()

    local stopped = false
    local function poll()
        if stopped then return end
        local attr = lfs.attributes(tmp)
        -- nil while the file is still being created, and again once the child has
        -- renamed it away: neither is a reset to zero.  Clamp, because the promised
        -- size is catalogue metadata and the body can overrun it — setPercentage
        -- does not clamp itself.
        if attr and attr.size then
            dialog:reportProgress(math.min(attr.size, total))
        end
        UIManager:scheduleIn(1, poll)
    end
    UIManager:scheduleIn(1, poll)

    return function()
        stopped = true
        UIManager:unschedule(poll)
        if dialog.close then dialog:close() else UIManager:close(dialog) end
        UIManager:setDirty("all", "full")
    end
end

--- Download one book, then optionally open it.
--@param item table a List item
--@param opts table { order_type, files, want_type, on_done, ask_before_open }
function M.run(plugin, item, opts)
    opts = opts or {}
    -- The setting, unless the caller overrode it.  A sample is a few pages, and
    -- putting a cover page in front of them would push the sample out.
    if opts.no_cover == nil and Config.get("cover_in_epub") == false then
        opts.no_cover = true
    end

    local dir = Config.get("download_dir") or Config.DEFAULT_DOWNLOAD_DIR
    if lfs.attributes(dir, "mode") ~= "directory" then
        local ok, err = mkdir(dir)
        if not ok then
            M.errorMessage("ساخته‌نشدن پوشه‌ی دانلودها: " .. tostring(err))
            return
        end
    end

    -- The extension is only known after the order reply; guess from what the row
    -- says so the progress dialog and the log have a name to show.  A sample
    -- always gets its own file, next to the book it is a sample of.
    local guess = (item.has_pdf and not item.has_epub) and "pdf" or "epub"
    local preview = (opts.order_type == Api.ORDER.PREVIEW)
    if preview then guess = "epub" end
    local filename = M.filename(item, guess)
    if preview then
        filename = filename:gsub("%.epub$", "") .. " (نمونه).epub"
    end
    local target = dir .. "/" .. filename
    local tmp = target .. M.TEMP_SUFFIX

    logger.dbg("download:", item.id, "->", target, "backend:", backend.name,
               "order_type:", tostring(opts.order_type))

    -- The child owns the socket, so it cannot drive the parent's progress bar.
    -- It does not need to: it is already writing to a file we know the name of.
    -- Watch that instead.  Only worth it when the size is known up front.
    local expected
    local files = opts.files or (item.raw and item.raw.files)
    if files and opts.want_type then
        for _, fe in ipairs(files) do
            if fe.type == opts.want_type then expected = fe.size end
        end
    end

    -- A bar needs a size to count against; without one, a message is all there
    -- is.  (`expected and nil or "…"` would be `"…"` every time — the `and`
    -- binds first and hands the `or` a nil.)
    local stop_progress
    local loading
    if expected then
        stop_progress = watchProgress(tmp, expected, "در حال دریافت " .. (item.title or ""))
    else
        loading = "در حال دریافت کتاب…"
    end

    Async.cancellable(
        function()
            return fetchAndDecrypt(item, target, opts)
        end,
        function(res)
            if stop_progress then stop_progress() end
            if res and res.error then
                logger.err("download:", res.error)
                -- A purchase the account has not made.  Not a failure: the server
                -- said where to buy it, so say so rather than swallowing it.
                if res.payment_url and res.payment_url ~= "" then
                    M.notOwnedError(item, res)
                else
                    M.errorMessage(res.error)
                end
                return
            end
            logger.dbg("download: ok", res.bytes, "bytes ->", res.path,
                       "cover:", tostring(res.cover))
            if opts.on_done then opts.on_done(res) return end
            M.afterDownload(plugin, item, res, opts)
        end,
        function(err, res)
            if stop_progress then stop_progress() end
            if type(res) == "table" and res.auth_expired and not opts._retried_auth and plugin and plugin.onNeedLogin then
                Config.clearSession()
                local retry_opts = {}
                for k, v in pairs(opts) do retry_opts[k] = v end
                retry_opts._retried_auth = true
                plugin:onNeedLogin(function()
                    M.run(plugin, item, retry_opts)
                end)
                return
            end
            if type(res) == "table" and res.payment_url and res.payment_url ~= "" then
                M.notOwnedError(item, res)
                return
            end
            M.errorMessage("دانلود ناموفق: " .. tostring(err))
        end,
        function()
            if stop_progress then stop_progress() end
            os.remove(tmp)
            M.errorMessage("لغو شد.")
        end,
        loading
    )
end

--- The dialog after a successful download: open it, or leave it.
--@param opts table ask_before_open false forces it open, as a sample does
function M.afterDownload(plugin, item, res, opts)
    local ConfirmBox = require("ui/widget/confirmbox")
    local ask
    if opts and opts.ask_before_open ~= nil then
        ask = opts.ask_before_open
    else
        ask = Config.get("ask_before_open")
    end
    if not ask then
        if ReaderUI then ReaderUI:showReader(res.path) end
        return
    end
    UIManager:show(ConfirmBox:new{
        text = ("%s\n\n%s بایت — ذخیره شد در:\n%s"):format(
            item.title, tostring(res.bytes), res.path),
        ok_text = "باز کردن",
        cancel_text = "بستن",
        ok_callback = function()
            if ReaderUI then ReaderUI:showReader(res.path) end
        end,
    })
end

--- Test seam: the blocking half of a download, without the UI around it.
--- `harnesses/lua/smoke` calls this to run the whole chain headlessly.
M._fetchAndDecrypt = fetchAndDecrypt

function M.errorMessage(text)
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{ text = text, timeout = 6 })
end

--- A «خرید» on a book the account does not own.  The order comes back with a
--- payment URL and no file, which is the server saying "buy it first" — not a
--- broken request.  Offer the link, because on a Kindle that is the only place
--- the purchase can happen.
function M.notOwnedError(item, res)
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = ("«%s» در کتابخانه‌تان نیست و باید خریداری شود.\n\n%s"):format(
            item.title or tostring(item.id), res.payment_url),
        ok_text = "کپی لینک خرید",
        cancel_text = "بستن",
        ok_callback = function()
            if Device and Device.input and Device.input.setClipboardText then
                Device.input.setClipboardText(res.payment_url)
            end
            M.errorMessage("لینک خرید در کلیپ‌بورد کپی شد.")
        end,
    })
end

return M