--[[--
طاقچه on KOReader.

Search, browse and download from taaghche.com from inside the reader's menu.
Each user brings their own account; nothing is baked in.

    _meta.lua        what the plugin loader shows
    main.lua         this — the plugin object and the glue
    _core/           api, session/config, caches, lists, the download chain
    _core/crypto/    AES + ChaCha20 in pure Lua, with a libcrypto fast path
    _part/           the screens: menu, login, search, browse, library, book
    ui/              TaaghcheMenu, a Menu with a cover column

**How a download reaches the disk.**  `order/book` needs a session whose JWT says
`op:"Android"` — the site's own login mints `op:"Site"` and returns
`indexData:""` forever — so the login path in `_part.login` is load-bearing, not
cosmetic.  The reply carries a pre-signed SeaweedFS URL plus an `indexData` blob
that unwraps, through two AES rounds, into the per-book key the container is
decrypted with.  `_core.crypto` does that in pure Lua on any architecture and
switches to libcrypto when it is there.

**Requires.**  Every module here is required as `_core.x`, `ui.x` or `_part.x`,
which works because `plugin_loader` prepends the plugin's own directory to
`package.path` (`frontend/pluginloader.lua:285`).

@module taaghche
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")

local Config = require("_core.config")
local Store = require("_core.store")
local Backend = require("_core.crypto.backend")
local logger = require("_core.log")

local MenuPart = require("_part.menu")
local LoginPart = require("_part.login")
local SearchPart = require("_part.search")
local BrowsePart = require("_part.browse")
local LibraryPart = require("_part.library")
local BookPart = require("_part.bookdetails")

local Taaghche = WidgetContainer:extend{
    name = "Taaghche",
    is_doc_only = false,
}

function Taaghche:init()
    Config.load()
    logger.setPath(Config.DATA_DIR .. "/taaghche.log")
    logger.reset()
    Store.ensureDirs()

    logger.dbg("==== taaghche: init")
    logger.dbg("data:", Config.DATA_DIR)
    logger.dbg("crypto backend:", Backend.name)
    logger.dbg("signed in:", tostring(Config.isSignedIn()))

    -- Registering is the plugin's own job.  `FileManagerMenu` only walks
    -- `self.registered_widgets` (filemanagermenu.lua:870) and nothing puts a
    -- plugin in that list — `opds`, `kosync` and `wallabag` each call this from
    -- their init.  Defining `addToMainMenu` on the class is not enough; without
    -- this line the plugin loads cleanly, works everywhere, and has no entry.
    --
    -- `ui.menu` is absent when the plugin is instantiated outside the file
    -- manager, so this stays conditional rather than assumed.
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
        logger.dbg("registered into the main menu")
    else
        logger.warn("no ui.menu — the menu entry will be missing")
    end
end

--------------------------------------------------------------- glue

function Taaghche:addToMainMenu(menu_items)
    return MenuPart.addToMainMenu(self, menu_items)
end

--- Run `fn` once the network is up.  Returns true when it was deferred.
--
-- Every screen used to call `NetworkMgr:willRerunWhenOnline` itself, and that has
-- a hole in it, documented in manager.lua:
--
--     NOTE: If you're currently connected but without Internet access
--     (i.e., isConnected and not isOnline), it will just attempt to re-connect,
--     *without* running the callback.
--
-- Wi-Fi off with a lease still on the interface is exactly that state, so the
-- callback is dropped, `beforeWifiAction()` reconnects, and nothing ever calls
-- us back.  On the device this swallowed the login whole: the credentials were
-- never even written.  So the retry is kept here, and `onNetworkConnected` — which
-- KOReader does deliver to a registered plugin, the way calibre/kosync/autosuspend
-- use it — picks it up.  A `done` flag makes the two paths mutually exclusive,
-- because when the callback *is* delivered it arrives asynchronously and would
-- otherwise run the task twice.
--
-- **`fn` must be the work, not the caller.**  This first took a flag and returned
-- it, so callers wrote `if plugin:whenOnline(function() M.run(...) end) then return end`
-- — and `M.run` gates again on the way in.  Online, `willRerunWhenOnline` returns
-- false, we call `run`, `run` calls `M.run`, which calls `whenOnline`, which
-- returns false, and so on: **stack overflow**, from the login button, on the
-- device.  The old `willRerunWhenOnline` shape only survived that because its
-- callback was never invoked when it returned false.  So `whenOnline` now just
-- runs `fn`, and every screen splits its gate from its fetch.
function Taaghche:whenOnline(fn)
    local done = false
    local function run()
        if done then return end
        done = true
        self._pending_network = nil
        fn()
    end
    if NetworkMgr:willRerunWhenOnline(run) then
        -- Deferred, or dropped by the documented hole above.  Whichever happens
        -- first wins; `done` makes the other a no-op.
        self._pending_network = run
    else
        run()
    end
end

--- KOReader broadcasts this when the link comes back up, including from a
--- `beforeWifiAction` it ran on our behalf.
function Taaghche:onNetworkConnected()
    local retry = self._pending_network
    if not retry then return end
    logger.dbg("network: back — running the deferred action")
    UIManager:nextTick(retry)
end

--------------------------------------------------------------- `ctx` travels with it so the downloader knows which screen to come back to.
--- `force` skips the details cache, which is what «بروزرسانی» on the book screen
--- is for.
function Taaghche:onOpenBook(item, ctx, force)
    BookPart.open(self, item, ctx or {}, force)
end

--- Anything that needs a session checks here first.  With credentials on file it
--- re-logins silently; without, it asks.
function Taaghche:onNeedLogin(resume)
    if Config.hasCredentials() then
        LoginPart.login(self, Config.get("contact"), Config.get("password"), resume)
    else
        self:loginDialog(resume)
    end
end

function Taaghche:loginDialog(on_done)
    return LoginPart.dialog(self, function(contact, password)
        LoginPart.login(self, contact, password, on_done)
    end)
end

--------------------------------------------------------------- teardown

--- Drop every cached cover/details reference.  `Menu:updateItems` frees the
--- widgets embedded in rows, and our `item.state` lives on `item_table` — so a
--- menu left on the stack would hand KOReader a freed widget to paint.
function Taaghche:_teardown(hook)
    self._closed = true
    logger.dbg("==== taaghche:", hook or "close")
end

function Taaghche:onExit()
    return self:_teardown("exit")
end

function Taaghche:onCloseWidget()
    return self:_teardown("close")
end

return Taaghche