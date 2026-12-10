--[[--
KOReader, off the device.

The plugin is written against KOReader's modules, and this harness runs it under
plain LuaJIT on a Mac.  Everything KOReader provides is registered here in
`package.loaded` before the plugin is required:

  socket.http / ltn12 / socketutil / socket   a curl-backed transport
  json                                        dkjson 2.10 — the real library,
                                              which is what KOReader ships
                                              (base/thirdparty/dkjson)
  ffi/sha2                                    the real koreader-base module
  datastorage / device / util / lfs           small, honest stand-ins
  ui/**, apps/**                              empty widget factories, enough for
                                              a module to load and be built

The transport is the one that matters: `Api.request` hands `http.request` a table
and expects `body, code, headers, status`, so the stub runs curl, then feeds the
response through the caller's sink in chunks — which exercises the sink plumbing
the download path depends on, even though the bytes arrive from a file.

Used as `local Stubs = require("stubs"); Stubs.install{ data_dir = "/tmp/x" }`.

@module smoke.stubs
]]

local M = {}

local HERE = (...):match("^(.*)%.[^%.]*$") or "."
if HERE == "" then HERE = "." end

-- The widget module names the plugin's UI half requires.  They are never
-- instantiated for real here; `:extend` and `:new` just have to exist.
local KO_MODULES = {
    "ui/uimanager", "ui/trapper", "ui/network/manager", "ui/size", "ui/font",
    "ui/geometry", "ui/rendertext", "ui/gesturerange", "ui/time", "ui/event",
    "ui/widget/menu", "ui/widget/infomessage",
    "ui/widget/confirmbox", "ui/widget/inputdialog", "ui/widget/multiinputdialog",
    "ui/widget/inputtext", "ui/widget/imagewidget", "ui/widget/textboxwidget",
    "ui/widget/textwidget", "ui/widget/scrolltextwidget", "ui/widget/progressbarwidget",
    "ui/widget/horizontalgroup", "ui/widget/verticalgroup",
    "ui/widget/horizontalspan", "ui/widget/verticalspan",
    "ui/widget/container/widgetcontainer", "ui/widget/container/inputcontainer",
    "ui/widget/titlebar", "ui/widget/buttontable", "ui/widget/buttondialog",
    "ui/widget/focusmanager", "ui/widget/scrollhtmlwidget", "ui/widget/iconbutton",
    "ui/widget/linewidget", "ui/widget/overlapgroup", "ui/widget/pathchooser",
    "ui/widget/imageviewer",
    "ui/widget/container/framecontainer", "ui/widget/container/centercontainer",
    "ui/widget/container/leftcontainer",
    "apps/reader/readerui",
}

-- `ui/downloadmgr` is a plain table, not a widget class: `:new{}` returns the
-- object itself and `:chooseDir(dir)` shows a PathChooser.  Stubbed so the
-- settings menu can be *opened* in a test and the folder it would pick recorded.

local data_dir = "/tmp/tq_smoke_data"

--------------------------------------------------------------- a fake widget

--- A widget class: `:extend{...}` makes a subclass, `:new{...}` an instance.
--- Anything the plugin reads off it comes back nil or a callable, which is what
--- a module needs in order to *load*.
local function widget_class(name)
    local cls = { _name = name }
    cls.__index = cls
    function cls.extend(_, extra)
        local sub = {}
        for k, v in pairs(cls) do sub[k] = v end
        for k, v in pairs(extra or {}) do sub[k] = v end
        sub._name = (extra and extra._name) or name
        sub.__index = sub
        setmetatable(sub, { __index = cls, __call = function(c, t) return c.new(c, t) end })
        return sub
    end
    -- Methods the plugin's dialogs call on a shown widget.
    cls.show = function() end
    cls.close = function() end
    cls.reportProgress = function() end
    cls.free = function() end
    cls.onCloseWidget = function() end
    cls.paintTo = function() end
    cls.getSize = function() return { w = 0, h = 0 } end
    cls.getHeight = function() return 0 end
    cls.getRefreshRegion = function(self) return self.dimen end
    cls.getFocusItem = function() return nil end
    cls.moveFocusTo = function() end
    cls.setText = function() end
    cls.setTitle = function() end
    cls.setSubTitle = function() end

    function cls.new(c, t)
        local inst = setmetatable({}, { __index = c })
        for k, v in pairs(t or {}) do inst[k] = v end
        -- WidgetContainer/_init does this before init(), and dialogs assign into
        -- both tables from there.
        inst.key_events = inst.key_events or {}
        inst.ges_events = inst.ges_events or {}
        if inst.init then inst:init() end
        return inst
    end
    return cls
end

--------------------------------------------------------------- curl transport

local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

--- Every request the transport saw, with the headers as we handed them over.
--- `M.requests` is what lets the test assert that a POST carried a
--- Content-Length — the one thing LuaSocket silently replaces with
--- `Transfer-Encoding: chunked` when it is missing.
local requests = nil

--- Run curl and hand the response to `sink`.
local function curl(t)
    local url = t.url
    if not url then return nil, "no url" end
    if requests then
        requests[#requests + 1] = { url = url, method = t.method or "GET",
                                    headers = t.headers or {} }
    end

    local body_file = os.tmpname()
    local hdr_file = os.tmpname()
    local out_file = os.tmpname()

    local cmd = { "curl", "-s", "-S", "--max-time", "600",
                  "-o", shell_quote(out_file),
                  "-D", shell_quote(hdr_file),
                  "-w", "%{http_code}" }

    if t.method and t.method ~= "GET" then
        cmd[#cmd + 1] = "-X"
        cmd[#cmd + 1] = t.method
    end
    for k, v in pairs(t.headers or {}) do
        cmd[#cmd + 1] = "-H"
        cmd[#cmd + 1] = shell_quote(k .. ": " .. v)
    end
    -- LuaSocket's http.request takes the request body as an ltn12 *source*,
    -- never as a `body` field, so drain the source into a file for curl.
    if t.source then
        local f = io.open(body_file, "wb")
        local chunk = t.source()
        while chunk do f:write(chunk); chunk = t.source() end
        f:close()
        cmd[#cmd + 1] = "--data-binary"
        cmd[#cmd + 1] = shell_quote("@" .. body_file)
    end
    cmd[#cmd + 1] = shell_quote(url)

    local p = io.popen(table.concat(cmd, " ") .. " 2>/dev/null")
    local code = p:read("a") or "000"
    p:close()
    os.remove(body_file)

    -- headers
    local headers = {}
    local hf = io.open(hdr_file, "r")
    if hf then
        local status
        for line in hf:lines() do
            line = line:gsub("\r$", "")
            if line:match("^HTTP/") then status = line
            else
                local k, v = line:match("^([^:]+):%s*(.*)$")
                if k then headers[k:lower()] = v end
            end
        end
        hf:close()
    end
    os.remove(hdr_file)

    -- body → sink, in chunks
    local bytes = 0
    local bf = io.open(out_file, "rb")
    if bf then
        while true do
            local chunk = bf:read(65536)
            if not chunk or chunk == "" then break end
            bytes = bytes + #chunk
            if t.sink then t.sink(chunk) end
        end
        bf:close()
    end
    os.remove(out_file)

    return bytes, tonumber(code) or 0, headers, status
end

--------------------------------------------------------------- a fake lfs

local function lfs_stub()
    local mod = {}
    local function run(cmd)
        -- the redirect has to wrap the whole command: `a && b 2>/dev/null` only
        -- redirects `b`, and `mkdir … && echo y` would then print its error
        local p = io.popen("( " .. cmd .. " ) 2>/dev/null")
        local out = (p:read("a") or ""):gsub("%s+$", "")
        p:close()
        return out
    end
    function mod.attributes(path, what)
        local q = shell_quote(path)
        local isdir = run("[ -d " .. q .. " ] && echo y") == "y"
        local isfile = run("[ -f " .. q .. " ] && echo y") == "y"
        if not isdir and not isfile then return nil end
        local size = tonumber(run("stat -f%z " .. q)) or 0
        local mtime = tonumber(run("stat -f%m " .. q)) or 0
        return { mode = isdir and "directory" or "file", size = size, modification = mtime }
    end
    function mod.mkdir(path)
        if run("mkdir " .. shell_quote(path) .. " && echo y"):find("y") then return true end
        return nil, "file exists"
    end
    function mod.dir(path)
        local out = run("ls -A " .. shell_quote(path))
        local entries, i = {}, 0
        for line in out:gmatch("[^\n]+") do entries[#entries + 1] = line end
        return function()
            i = i + 1
            return entries[i]
        end
    end
    return mod
end

--------------------------------------------------------------- install

function M.install(opts)
    opts = opts or {}
    data_dir = opts.data_dir or data_dir

    os.execute("mkdir -p " .. data_dir)
    os.execute("rm -f " .. data_dir .. "/taaghche.log")

    ------------------------------------------------- json + sha2 (the real ones)
    package.path = HERE .. "/?.lua;" .. package.path
    package.loaded["json"] = require("json")
    package.loaded["ffi/sha2"] = require("ko_sha2")

    ------------------------------------------------- sockets
    local base_time = os.time()
    package.loaded["socket"] = {
        gettime = function() return base_time + (os.clock() % 1000) / 1000 end,
    }

    package.loaded["ltn12"] = {
        sink = {
            table = function(t)
                return function(chunk) t[#t + 1] = chunk return 1 end
            end,
            file = function(f)
                return function(chunk) if chunk then f:write(chunk) end return 1 end
            end,
        },
        source = {
            string = function(s)
                local pos = 1
                return function()
                    if pos > #s then return nil end
                    local chunk = s:sub(pos, pos + 65535)
                    pos = pos + #chunk
                    return chunk
                end
            end,
        },
    }

    local timeouts = {}
    package.loaded["socketutil"] = {
        set_timeout = function(self_or_a, a, b)
            timeouts.connect, timeouts.transfer = a, b
        end,
        reset_timeout = function() timeouts.connect, timeouts.transfer = nil, nil end,
        table_sink = function(t) return { write = function(_, c) t[#t + 1] = c end } end,
    }

    package.loaded["socket.http"] = {
        request = function(t)
            local bytes, code, headers, status = curl(t)
            return bytes, code, headers, status
        end,
    }

    -- Deliberately **no** `os.mkdir` here.  KOReader extends `os` with `rename`
    -- and `remove` but not `mkdir`; the stub used to supply one, which is exactly
    -- what let `_core/config.lua` call it and crash on the device — the write ran
    -- in a button callback, `os.mkdir` was nil, and nothing between there and the
    -- event loop caught it.  If the plugin ever needs a directory again, it needs
    -- `lfs.mkdir`, and the smoke test will say so.

    ------------------------------------------------- KOReader
    package.loaded["datastorage"] = {
        getDataDir = function() return data_dir end,
        getSettingsDir = function() return data_dir end,
    }

    local clipboard = { text = nil }
    package.loaded["device"] = {
        home = opts.home or "/tmp/tq_smoke_home",
        input = {
            group = { Back = "Back", Home = "Home", PgFwd = "PgFwd", Any = "Any" },
            setClipboardText = function(_, t) clipboard.text = t end,
            getClipboardText = function() return clipboard.text end,
        },
        hasKeys = function() return true end,
        isTouchDevice = function() return opts.touch ~= false end,
        hasDPad = function() return opts.dpad == true end,
        hasClipboard = function() return opts.clipboard ~= false end,
        hasFrontlight = function() return false end,
        screen = {
            getWidth = function() return 758 end,
            getHeight = function() return 1024 end,
            scaleBySize = function(_, n) return n end,
        },
        hasKeyboard = function() return false end,
    }
    package.loaded["device"].screen.getSize = function() return { w = 758, h = 1024 } end
    M.clipboard = clipboard

    package.loaded["ffi/blitbuffer"] = {
        COLOR_WHITE = 0xFFFFFF, COLOR_BLACK = 0x000000,
        COLOR_GRAY_3 = 0x808080, COLOR_GRAY_D = 0x555555,
        COLOR_LIGHT_GRAY = 0xDDDDDD, COLOR_GRAY_E = 0xEEEEEE,
        COLOR_DARK_GRAY = 0x444444,
    }

    package.loaded["util"] = {
        trim = function(s) return (tostring(s):gsub("^%s+", "")):gsub("%s+$", "") end,
        htmlEntitiesToUtf8 = function(s)
            return (tostring(s):gsub("&apos;", "'"):gsub("&quot;", '"')
                    :gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&"))
        end,
        fileExists = function(p)
            local f = io.open(p, "rb")
            if f then f:close() return true end
            return false
        end,
        -- KOReader's: replace odd characters, keep it under `limit` bytes
        getSafeFilename = function(name, path, limit)
            limit = limit or 240
            local safe = tostring(name):gsub("[/%c]", "_"):gsub("^%s+", ""):gsub("%s+$", "")
            if #safe > limit then
                local ext = safe:match("^(.*%.)[%w]+$") or ""
                safe = safe:sub(1, limit - #ext) .. ext
            end
            return safe
        end,
        splitToChars = function(s)
            local out = {}
            for i = 1, #s do out[#out + 1] = s:sub(i, i) end
            return out
        end,
        timestamp = function() return os.time() end,
    }

    package.loaded["libs/libkoreader-lfs"] = lfs_stub()

    for _, name in ipairs(KO_MODULES) do
        package.loaded[name] = widget_class(name)
    end

    -- The Menu base class.  `TaaghcheMenu` overrides `_recalculateDimen` and
    -- calls the real one, so the stub has to have it — and so do the other three
    -- the list screen relies on.
    local menu_stub = package.loaded["ui/widget/menu"]
    -- Faithful where `TaaghcheMenu` depends on it: the row height comes from the
    -- available height over `perpage`, and `perpage` from `items_per_page`.
    menu_stub._recalculateDimen = function(self)
        self.perpage = self.items_per_page or self.perpage or 10
        local w = (self.inner_dimen and self.inner_dimen.w) or 600
        local h = (self.inner_dimen and self.inner_dimen.h) or 600
        self.item_dimen = { x = 0, y = 0, w = w,
                            h = math.floor(h / math.max(1, self.perpage)) }
    end
    menu_stub.mergeTitleBarIntoLayout = function() end
    menu_stub.updateItems = function() end
    menu_stub.switchItemTable = function() end
    menu_stub.onCloseWidget = function() end
    menu_stub.getPageNumber = function() return 1 end

    -- The tap path, `menu.lua:1364`.  It is here because of what it does *after*
    -- the row's callback: `onMenuSelect` runs `close_callback` for every leaf
    -- row, whether or not the menu was closed.  A stub without it cannot show
    -- that a list screen's hook fires once per book instead of once per close.
    menu_stub.onMenuChoice = function(self, item)
        if item.callback then item.callback() end
        return true
    end
    menu_stub.onMenuSelect = function(self, item)
        if item.sub_item_table == nil then
            if item.select_enabled == false then return true end
            if item.select_enabled_func and not item.select_enabled_func() then
                return true
            end
            self:onMenuChoice(item)
            if self.close_callback then self.close_callback() end
        else
            self.item_table.title = self.title
            table.insert(self.item_table_stack or {}, item.sub_item_table)
            self:switchItemTable(item.text, item.sub_item_table)
        end
        return true
    end

    -- Class fields the plugin reads off TextBoxWidget rather than off an instance.
    local tbw = package.loaded["ui/widget/textboxwidget"]
    tbw.line_height = 1.2
    tbw.getFontSizeToFitHeight = function(_, h, lines)
        return math.floor(h / math.max(1, lines) / tbw.line_height)
    end
    -- UIManager / NetworkMgr are modules, not widget classes
    -- Every one of these is a *method*: KOReader calls `UIManager:nextTick(f)`,
    -- so the callback arrives as the second argument.  A `function(f)` here took
    -- the UIManager itself and tried to call it.
    -- A widget class has no fields, and `Size.padding.default` is indexed on every
    -- dialog.  Real-ish values, in the same order of magnitude as KOReader's.
    package.loaded["ui/size"] = {
        padding = { small = 4, default = 8, large = 16, button = 12, fullscreen = 16,
                    buttontable = 4 },
        border  = { thin = 1, medium = 2, thick = 4, default = 2, window = 2 },
        span    = { horizontal_small = 4, horizontal_default = 8, vertical_default = 8 },
        line    = { medium = 2 },
        margin  = { default = 4, title = 4 },
        radius  = { default = 4 },
        item    = { height_big = 32 },
        width   = { medium = 200 },
    }

    -- A face carries the size the plugin reads back off it, plus the freetype
    -- handle `getTextHeight`-style code asks for the ascender.
    package.loaded["ui/font"] = {
        getFace = function(_, name, size)
            size = size or 20
            return {
                face = name, size = size,
                ftsize = { getHeightAndAscender = function() return size + 4 end },
            }
        end,
    }

    -- Enough of RenderText for `_fitBookRows` to run: measure by character count
    -- and truncate at the same width, so the arithmetic is exercised even though
    -- no glyphs are.
    package.loaded["ui/rendertext"] = {
        sizeUtf8Text = function(_, x, y, face, text, _, _)
            return { x = #tostring(text) * (face.size or 16) * 0.5, y = (face.size or 16) }
        end,
        getSubTextByWidth = function(_, text, face, max_w, _, _)
            local per = (face.size or 16) * 0.5
            if per <= 0 then return text end
            local n = math.floor(max_w / per)
            if #tostring(text) <= n then return text end
            return tostring(text):sub(1, n)
        end,
        truncateTextByWidth = function(_, text, face, max_w, _, _)
            local per = (face.size or 16) * 0.5
            if per <= 0 then return text end
            return tostring(text):sub(1, math.floor(max_w / per))
        end,
    }

    package.loaded["ui/geometry"] = {
        new = function(_, t)
            local g = setmetatable(t or {}, {})
            g.__index = g
            function g:copy() return require("ui/geometry").new(g, { x = g.x, y = g.y, w = g.w, h = g.h }) end
            function g:combine(o)
                return { x = math.min(self.x, o.x), y = math.min(self.y, o.y),
                         w = math.max(self.x + self.w, o.x + o.w) - math.min(self.x, o.x),
                         h = math.max(self.y + self.h, o.y + o.h) - math.min(self.y, o.y) }
            end
            function g:contains(p)
                return p and p.x >= self.x and p.x <= self.x + self.w
                    and p.y >= self.y and p.y <= self.y + self.h
            end
            return g
        end,
    }

    -- `scheduleIn` records instead of running: the cover fetch is debounced, so a
    -- test that wants it to fire says so.  Running every timer immediately would
    -- also start the progress bar's poll loop, which re-arms itself forever.
    local scheduled = {}
    -- `show`/`close` keep a stack, so a test can say what an action *put on the
    -- screen* and not just what it called.
    local shown = {}
    package.loaded["ui/uimanager"] = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function(_, w)
            for i = #shown, 1, -1 do
                if shown[i] == w then table.remove(shown, i) end
            end
        end,
        nextTick = function(_, f) f() end,
        scheduleIn = function(_, t, f) scheduled[#scheduled + 1] = { t = t, f = f } end,
        unschedule = function() end,
        setDirty = function() end, forceRePaint = function() end,
        broadcastEvent = function(_, e) M.last_event = e end,
        isWidgetShown = function() return true end,
        preventStandby = function() end, allowStandby = function() end,
    }
    M.scheduled = scheduled
    M.shown = shown
    M.flushScheduled = function()
        local pending = scheduled
        scheduled = {}
        for _, s in ipairs(pending) do s.f() end
    end

    -- `Menu:_recalculateDimen` falls back to this when there is no cover column.
    G_reader_settings = {
        readSetting = function(_, k) return (k == "items_per_page") and 10 or nil end,
    }
    -- Mirror of the real manager, including the hole that documents itself at
    -- manager.lua:735: offline *and* not connected, the callback is handed to
    -- beforeWifiAction and comes back; offline but still connected, it is dropped
    -- and nothing calls us back.  `Stubs.net.online` flips it from a test.
    local net = {
        online = opts.online ~= false,
        connected = opts.connected ~= false,
        pending = nil,
    }
    function net:isOnline() return self.online end
    function net:isConnected() return self.connected end
    function net:willRerunWhenOnline(cb)
        if self.online then return false end
        if not self.connected then self.pending = cb end
        return true
    end
    package.loaded["ui/network/manager"] = net
    M.net = net
    -- Faithful to the real Trapper in the one respect that matters: it yields
    -- once and reads the resumer's argument.  A nil is "the trap widget was
    -- dismissed".  The test resumes it the way the poll timer does; anything else
    -- resuming it with nil is the bug this exists to catch.
    local trapper = {}
    trapper.wrap = function(_, f)
        local co = coroutine.create(f)
        trapper.co = co
        return coroutine.resume(co)
    end
    trapper.dismissableRunInSubprocess = function(_, task)
        local go_on = coroutine.yield()
        if not go_on then return false end          -- dismissed
        return true, task()
    end
    package.loaded["ui/trapper"] = trapper
    package.loaded["apps/reader/readerui"] = {
        showReader = function() end,
    }

    -- The download manager: records what it was asked to start in, and lets a
    -- test confirm a path the way PathChooser does.
    local dm = { title = nil, onConfirm = function() end, started = nil, confirmed = nil }
    dm.new = function(_, from_o)
        local o = {}
        for k, v in pairs(from_o or {}) do o[k] = v end
        setmetatable(o, { __index = dm })
        dm.last = o
        return o
    end
    function dm:chooseDir(dir)
        dm.started = dir
        M.confirmDir = function(path) dm.last.onConfirm(path) end
    end
    package.loaded["ui/downloadmgr"] = dm
    M.downloadmgr = dm

    -- KOReader extends `os` with `rename` and `remove` — and *not* with `mkdir`,
    -- which is only `lfs.mkdir`.  `Epub.addCover` renames a temp over the book, so
    -- a plain Lua `os` would fail the rename and nothing else.
    os.rename = function(from, to)
        local p = io.popen("( mv " .. shell_quote(from) .. " " .. shell_quote(to)
                           .. " ) 2>&1")
        local out = (p:read("a") or ""):gsub("%s+$", "")
        p:close()
        if out == "" then return true end
        return nil, out
    end

    M.data_dir = data_dir
    M.timeouts = timeouts
    M.requests = {}
    requests = M.requests
    return M
end

return M