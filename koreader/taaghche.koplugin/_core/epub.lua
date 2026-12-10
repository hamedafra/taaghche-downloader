--[[--
Putting the cover **inside** the book.

A Taaghche epub carries no images at all.  `14771-plain.epub` is 40 files —
`mimetype`, `content.opf`, `toc.ncx`, two stylesheets, 35 XHTML chapters — and
not one jpg.  No cover in the manifest, no `<meta name="cover">`, no cover page
in the spine.  The cover lives on `img.taaghche.com` and nowhere else, so a book
downloaded here arrives with none, in any reader.

We have the cover already: `Store.getCachedCover` keeps it next to everything
else, and the menu fetched it to draw the list.  So the download ends by rewriting
the epub with four things added, all of them standard:

    manifest   <item href="tq-cover.jpeg" properties="cover-image"/>   (EPUB 3)
               <item href="tq-cover.xhtml" …/>                          the page
    metadata   <meta name="cover" content="tq-cover-image"/>           (EPUB 2)
    spine      <itemref idref="tq-coverpage"/>  — **first**, so it is page 1
    guide      <reference type="cover" href="tq-cover.xhtml"/>

The spine entry is what makes it *visible*; the manifest property and the guide
reference are what make it a cover to everything else.  The book gains one page.

**It is a rewrite, not an append.**  Adding an entry to a zip means the central
directory moves and every offset in it changes, and `content.opf` changes size
once it is patched — so the entries after it shift too.  Appending would work only
if nothing already in the archive changed, and the one file that must change is
the one whose size is baked into the directory.  So the whole archive is written
again, through `ffi/archiver`'s Writer, in the original order.

`mimetype` has to be **first and stored**, uncompressed, or the epub is not a
valid epub.  `setZipCompression` is a per-entry setting on the writer, not a
property of the archive, so: store → write `mimetype` → deflate → write the rest.

**It runs last, and it never destroys the book.**  The archive is written to
`.cover.tmp` and renamed over the original only when every step succeeded; a book
whose cover cannot be added is still the book, just without one.  Which is also
why every failure here is a return value and not a raise — the caller is a
download, and a download that wrote a good file should not lose it to a decoration.

@module taaghche.epub
]]

local logger = require("_core.log")

local M = {}

M.IMAGE_NAME = "tq-cover"
M.PAGE_NAME = "tq-coverpage"

--------------------------------------------------------------- the OPF

--- `<aBc>` classes, so a search for `</manifest>` does not care how the generator
--- capitalised it.
local function classes(tag)
    local out = {}
    for i = 1, #tag do
        local c = tag:sub(i, i)
        out[#out + 1] = "[" .. c:lower() .. c:upper() .. "]"
    end
    return table.concat(out)
end

local function close_tag(tag) return "</" .. classes(tag) .. ">" end

--- The directory an href is relative to: the OPF's own, which is the archive root
--- for every Taaghche book but is not guaranteed to be.
local function opf_dir(opf_name)
    local dir = tostring(opf_name or ""):match("^(.*)/[^/]*$")
    return (dir and dir ~= "") and (dir .. "/") or ""
end

--- `META-INF/container.xml` → the OPF's path inside the archive.
function M.opfFromContainer(container)
    if type(container) ~= "string" then return nil end
    return container:match('full%-path%s*=%s*"([^"]+)"')
end

--- Escape XML special characters so book titles cannot corrupt XHTML or OPF.
local function xml_escape(s)
    return (tostring(s or "")
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&apos;"))
end

--- Already a cover?  Taaghche's are not, but a re-run must not add a second one.
function M.hasCover(opf)
    if type(opf) ~= "string" then return false end
    return opf:find('properties%s*=%s*["\'][^"\']*cover%-image') ~= nil
        or opf:find('<[mM][eE][tT][aA][^>]*name%s*=%s*["\']cover["\']') ~= nil
end

--- Parse (width, height) from PNG IHDR or JPEG SOF markers, pure Lua.
function M.imageSize(data)
    if type(data) ~= "string" then return nil end
    local n = #data
    -- PNG: 8-byte signature + 4-byte length + "IHDR" + 4-byte width + 4-byte height
    if n >= 24 and data:sub(1, 8) == "\x89PNG\r\n\x1a\n" and data:sub(13, 16) == "IHDR" then
        local w1, w2, w3, w4, h1, h2, h3, h4 = data:byte(17, 24)
        local w = ((w1 * 256 + w2) * 256 + w3) * 256 + w4
        local h = ((h1 * 256 + h2) * 256 + h3) * 256 + h4
        if w > 0 and h > 0 then return w, h end
        return nil
    end
    -- JPEG: walk segments until a Start-Of-Frame (SOF) marker
    if n >= 4 and data:sub(1, 2) == "\xff\xd8" then
        local i = 3
        while i + 1 <= n do
            while i <= n and data:byte(i) ~= 0xFF do i = i + 1 end
            while i <= n and data:byte(i) == 0xFF do i = i + 1 end
            if i > n then break end
            local marker = data:byte(i)
            i = i + 1
            if marker == 0xD9 or marker == 0xDA then break end
            if marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8) then
                -- standalone marker, no payload
            else
                if i + 1 > n then break end
                local seg_len = data:byte(i) * 256 + data:byte(i + 1)
                if seg_len < 2 or i + seg_len - 1 > n then break end
                local is_sof = (marker >= 0xC0 and marker <= 0xCF)
                    and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC
                if is_sof and seg_len >= 7 then
                    local h = data:byte(i + 3) * 256 + data:byte(i + 4)
                    local w = data:byte(i + 5) * 256 + data:byte(i + 6)
                    if w > 0 and h > 0 then return w, h end
                end
                i = i + seg_len
            end
        end
    end
    return nil
end

--- The cover page: full-screen SVG wrapper (Calibre/EPUB standard) when image
--- dimensions are known, falling back to full-width <img>.
function M.coverPage(title, ext, width, height)
    local safe_title = xml_escape(title or "جلد")
    local img_href = M.IMAGE_NAME .. "." .. (ext or "jpeg")
    if width and height and width > 0 and height > 0 then
        return [[<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" dir="rtl" lang="fa">
<head>
<meta http-equiv="Content-Type" content="text/html; charset=UTF-8"/>
<title>]] .. safe_title .. [[</title>
<style type="text/css">
@page { margin: 0; padding: 0; }
html, body { margin: 0; padding: 0; width: 100%; height: 100%; text-align: center; }
div { margin: 0; padding: 0; width: 100%; height: 100%; text-align: center; }
svg { display: block; width: 100%; height: 100%; }
</style>
</head>
<body>
<div>
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" version="1.1" width="100%" height="100%" viewBox="0 0 ]] .. tostring(width) .. " " .. tostring(height) .. [[" preserveAspectRatio="xMidYMid meet">
<image width="]] .. tostring(width) .. [[" height="]] .. tostring(height) .. [[" xlink:href="]] .. img_href .. [["/>
</svg>
</div>
</body>
</html>
]]
    end
    return [[<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" dir="rtl" lang="fa">
<head>
<meta http-equiv="Content-Type" content="text/html; charset=UTF-8"/>
<title>]] .. safe_title .. [[</title>
<style type="text/css">
@page { margin: 0; padding: 0; }
html, body { margin: 0; padding: 0; width: 100%; height: 100%; text-align: center; }
img { width: 100%; height: 100%; max-width: 100%; max-height: 100%; object-fit: contain; }
</style>
</head>
<body><img src="]] .. img_href .. [[" alt="]] .. safe_title .. [["/></body>
</html>
]]
end

--- Patch an OPF.  Pure string work, and the part worth testing on its own: the
--- archiver around it is six lines, this is where a book is broken or not.
--@param opf string the OPF text
--@param opf_name string its path in the archive (kept for API compatibility; OPF hrefs are relative to the OPF directory)
--@param media_type string "image/jpeg" | "image/png"
--@param title string|nil
--@return string|nil, string?  the new OPF, or nil + why
function M.patchOPF(opf, opf_name, media_type, title, ext)
    if type(opf) ~= "string" or opf == "" then return nil, "empty OPF" end
    if M.hasCover(opf) then return nil, "already has a cover" end

    -- In EPUB, manifest/guide hrefs are resolved relative to the OPF's own
    -- directory, so files placed beside the OPF have no directory prefix here.
    local image_href = M.IMAGE_NAME .. "." .. (ext or "jpeg")
    local page_href = M.PAGE_NAME .. ".xhtml"
    local safe_title = xml_escape(title or "جلد")

    -- 1. the manifest
    local manifest_close = opf:find(close_tag("manifest"))
    if not manifest_close then return nil, "no </manifest>" end
    local manifest_items = ('\n    <item id="%s" href="%s" media-type="%s" properties="cover-image"/>'
            .. '\n    <item id="%s" href="%s" media-type="application/xhtml+xml"/>')
        :format(M.IMAGE_NAME, image_href, media_type, M.PAGE_NAME, page_href)
    opf = opf:sub(1, manifest_close - 1) .. manifest_items .. opf:sub(manifest_close)

    -- 2. the EPUB 2 metadata, which is what older readers still key on
    local metadata_close = opf:find(close_tag("metadata"))
    if metadata_close then
        opf = opf:sub(1, metadata_close - 1)
            .. ('\n    <meta name="cover" content="%s"/>'):format(M.IMAGE_NAME)
            .. opf:sub(metadata_close)
    end

    -- 3. the spine — **first**, so the cover is page 1
    local spine_open = opf:match("<" .. classes("spine") .. "[^>]*>")
    if spine_open then
        local at = opf:find(spine_open, 1, true)
        opf = opf:sub(1, at + #spine_open - 1)
            .. ('\n    <itemref idref="%s"/>'):format(M.PAGE_NAME)
            .. opf:sub(at + #spine_open)
    end

    -- 4. the guide.  Fill an empty `<guide/>`, append to an existing
    -- `<guide>…</guide>`, or add one before `</package>`.  Avoid `gsub` with
    -- the replacement string so `%` in a book title never triggers capture errors.
    local reference = ('\n    <reference type="cover" title="%s" href="%s"/>\n  ')
        :format(safe_title, page_href)
    local eg_start, eg_end = opf:find("<" .. classes("guide") .. "%s*/>")
    if eg_start then
        opf = opf:sub(1, eg_start - 1) .. "<guide>" .. reference .. "</guide>" .. opf:sub(eg_end + 1)
    else
        local guide_close = opf:find(close_tag("guide"))
        if guide_close then
            opf = opf:sub(1, guide_close - 1) .. reference .. opf:sub(guide_close)
        else
            local package_close = opf:find(close_tag("package"))
            if package_close then
                opf = opf:sub(1, package_close - 1)
                    .. "<guide>" .. reference .. "</guide>\n" .. opf:sub(package_close)
            end
        end
    end

    return opf
end

--------------------------------------------------------------- the image

--- JPEG or PNG, from the magic.  Taaghche serves JPEGs; a png would still be
--- stored under its own name rather than mislabelled.
function M.imageType(data)
    local head = (data or ""):sub(1, 8)
    if head:sub(1, 3) == "\xff\xd8\xff" then
        return "image/jpeg", "jpeg"
    elseif head == "\x89PNG\r\n\x1a\n" then
        return "image/png", "png"
    end
    return nil
end

--------------------------------------------------------------- the archive

--- These two are the seams.  The real ones are `ffi/archiver`; a test swaps them
--- for an in-memory pair and exercises everything above with real epubs.
function M.read(path)
    local ok, Archiver = pcall(require, "ffi/archiver")
    if not ok or not (Archiver and Archiver.Reader) then
        return nil, "ffi/archiver unavailable"
    end
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, reader.err or "cannot open the archive"
    end
    local files, order = {}, {}
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local content = reader:extractToMemory(entry.path)
            if content then
                files[entry.path] = content
                order[#order + 1] = entry.path
            end
        end
    end
    reader:close(true)
    if #order == 0 then return nil, "the archive holds no files" end
    return { files = files, order = order }
end

function M.write(path, archive)
    local ok, Archiver = pcall(require, "ffi/archiver")
    if not ok or not (Archiver and Archiver.Writer) then
        return nil, "ffi/archiver unavailable"
    end
    local writer = Archiver.Writer:new()
    if not writer:open(path, "zip") then
        return nil, writer.err or "cannot open the archive for writing"
    end

    local function fail(msg)
        writer:close()
        return nil, msg
    end

    for _, name in ipairs(archive.order) do
        local content = archive.files[name]
        if name == "mimetype" then
            -- first, and **stored**: an epub whose mimetype is deflated or is not
            -- the first entry is not a valid epub.  `setZipCompression` is a
            -- per-entry setting on the writer, not a property of the archive.
            if not writer:setZipCompression("store") then
                return fail(writer.err or "cannot store the mimetype")
            end
            if not writer:addFileFromMemory(name, content) then
                return fail(writer.err or "cannot write the mimetype")
            end
            if not writer:setZipCompression("deflate") then
                return fail(writer.err or "cannot deflate")
            end
        else
            if not writer:addFileFromMemory(name, content) then
                return fail(writer.err or ("cannot write " .. name))
            end
        end
    end

    writer:close()
    return true
end

--------------------------------------------------------------- the job

--- Add a cover to an epub, in place.
--@param epub_path string
--@param image string the image bytes
--@param title string|nil  the book's title, for the alt text and the guide
--@return true | nil, string?  what went wrong
function M.addCover(epub_path, image, title)
    local media_type = M.imageType(image)
    if not media_type then
        return nil, "not a jpeg or a png"
    end

    local archive, rerr = M.read(epub_path)
    if not archive then return nil, rerr end

    local container = archive.files["META-INF/container.xml"]
    local opf_name = container and M.opfFromContainer(container)
    if not opf_name or not archive.files[opf_name] then
        return nil, "no OPF in META-INF/container.xml"
    end

    local media_ext = media_type:match("image/(%w+)")
    local patched, perr = M.patchOPF(archive.files[opf_name], opf_name, media_type, title, media_ext)
    if not patched then
        -- "already has a cover" is not a failure, it is nothing to do
        if perr == "already has a cover" then return true end
        return nil, perr
    end
    archive.files[opf_name] = patched

    local prefix = opf_dir(opf_name)
    local img_w, img_h = M.imageSize(image)
    archive.files[prefix .. M.IMAGE_NAME .. "." .. media_ext] = image
    archive.files[prefix .. M.PAGE_NAME .. ".xhtml"] = M.coverPage(title, media_ext, img_w, img_h)
    -- Keep the order, with the two new files at the end.  `mimetype` stays first
    -- because it was first in the source and the order is walked as-is.
    archive.order[#archive.order + 1] = prefix .. M.IMAGE_NAME .. "." .. media_ext
    archive.order[#archive.order + 1] = prefix .. M.PAGE_NAME .. ".xhtml"

    -- Written beside the book and renamed over it, so a half-finished cover never
    -- costs the book itself.
    local tmp = epub_path .. ".cover.tmp"
    os.remove(tmp)
    local ok, werr = M.write(tmp, archive)
    if not ok then
        os.remove(tmp)
        return nil, werr
    end
    -- A rename over an existing file: `os.rename` is KOReader's, which is the
    -- POSIX one and does replace.
    local moved, merr = os.rename(tmp, epub_path)
    if not moved then
        os.remove(tmp)
        return nil, ("rename: %s"):format(tostring(merr))
    end

    logger.dbg("epub: cover added —", #image, "bytes of", media_type)
    return true
end

--- Test seam.
M._opf_dir = opf_dir

return M