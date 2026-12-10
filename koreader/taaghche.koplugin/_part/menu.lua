--[[--
The tree under «طاقچه» in KOReader's main menu.

Registered unconditionally but only *shown* from the file browser (`not
ui.view`), the same guard zlibrary uses: inside the reader the menu belongs to
the reader, and a browse list there would be a second window stack to tear down.

@module taaghche.part.menu
]]

local Size = require("ui/size")

local Config = require("_core.config")
local Store = require("_core.store")
local Backend = require("_core.crypto.backend")
local Login = require("_part.login")
local Search = require("_part.search")
local Browse = require("_part.browse")
local Library = require("_part.library")
local UI = require("_core.ui")
local logger = require("_core.log")

local M = {}

--------------------------------------------------------------- settings

--- A folder, chosen in KOReader's own path browser — the same `ui/downloadmgr`
--- zlibrary uses, so it is the same dialog and the same navigation.  It used to be
--- a `MultiInputDialog` you had to type a path into, which on an e-ink keyboard
--- means spelling out `/mnt/us/downloads/taaghche`.
--@param on_done function(path)  called later, when the dialog is confirmed
local function pickDir(title, current, on_done)
    local DownloadMgr = require("ui/downloadmgr")
    local lfs = require("libs/libkoreader-lfs")

    -- `chooseDir(dir)` starts there and nowhere else, and `PathChooser` does not
    -- cope with a directory that is not on disk — so fall back to its parent, and
    -- to the home directory when even that is missing.
    local start = current
    if start and lfs.attributes(start, "mode") ~= "directory" then
        start = start:match("^(.*)/[^/]+$")
    end
    if not (start and lfs.attributes(start, "mode") == "directory") then
        start = (require("device").home or "/mnt/us")
    end

    DownloadMgr:new{
        title = title,
        onConfirm = function(path)
            if path and path ~= "" then on_done(path) end
        end,
    }:chooseDir(start)
end

local function perPageMenu(plugin, touch_menu)
    local rows = {}
    for _, n in ipairs({ 10, 15, 20, 25, 30 }) do
        rows[#rows + 1] = {
            text = tostring(n),
            checked_func = function() return Config.get("per_page") == n end,
            callback = function()
                Config.set("per_page", n)
                if touch_menu then touch_menu:updateItems() end
            end,
        }
    end
    return rows
end

local function clearCacheMenu(plugin)
    return {
        {
            text = "جلدها",
            callback = function()
                local n, bytes = Store.clearAll("cover")
                UI.info(("%d جلد (%s کیلوبایت) پاک شد."):format(n, tostring(math.floor(bytes / 1024))), 3)
            end,
        },
        {
            text = "مشخصات کتاب‌ها",
            callback = function()
                local n, bytes = Store.clearAll("details")
                UI.info(("%d پرونده (%s کیلوبایت) پاک شد."):format(n, tostring(math.floor(bytes / 1024))), 3)
            end,
        },
        {
            text = "هر دو",
            callback = function()
                local n, bytes = Store.clearAll()
                UI.info(("%d پرونده (%s کیلوبایت) پاک شد."):format(n, tostring(math.floor(bytes / 1024))), 3)
            end,
        },
    }
end

local function settingsMenu(plugin, touch_menu)
    local rows = {}

    rows[#rows + 1] = {
        text = "پوشه‌ی دانلودها",
        help_text = Config.get("download_dir"),
        keep_menu_open = false,
        callback = function()
            pickDir("انتخاب پوشه‌ی دانلودها",
                    Config.get("download_dir") or Config.DEFAULT_DOWNLOAD_DIR,
                    function(path)
                        Config.set("download_dir", path)
                        UI.info("پوشه‌ی دانلودها:\n" .. path, 6)
                    end)
        end,
    }

    rows[#rows + 1] = {
        text = "کتاب در هر صفحه",
        sub_item_table = perPageMenu(plugin, touch_menu),
    }

    rows[#rows + 1] = {
        text = "نمایش جلد",
        checked_func = function() return Config.get("show_cover") end,
        callback = function()
            Config.set("show_cover", not Config.get("show_cover"))
            if touch_menu then touch_menu:updateItems() end
        end,
    }

    rows[#rows + 1] = {
        text = "جلد را در فایل بگذارد",
        help_text = "یک epub طاقچه هیچ عکسی ندارد؛ جلد از img.taaghche.com گرفته"
                    .. " و به فایل اضافه می‌شود",
        checked_func = function() return Config.get("cover_in_epub") ~= false end,
        callback = function()
            local v = Config.get("cover_in_epub") == false
            Config.set("cover_in_epub", v)
            if touch_menu then touch_menu:updateItems() end
        end,
    }

    rows[#rows + 1] = {
        text = "پرسیدن قبل از باز کردن کتاب",
        checked_func = function() return Config.get("ask_before_open") end,
        callback = function()
            Config.set("ask_before_open", not Config.get("ask_before_open"))
            if touch_menu then touch_menu:updateItems() end
        end,
    }

    rows[#rows + 1] = {
        text = "ثبت لاگ",
        help_text = Config.get("verbose_log") and "روشن — هر درخواست" or "فقط خطاها",
        checked_func = function() return Config.get("verbose_log") end,
        callback = function()
            local v = not Config.get("verbose_log")
            Config.set("verbose_log", v)
            logger.setVerbose(v)
            if touch_menu then touch_menu:updateItems() end
        end,
    }

    rows[#rows + 1] = {
        text = "پاک‌سازی حافظه‌ی نهان",
        sub_item_table = clearCacheMenu(plugin),
        separator = true,
    }

    rows[#rows + 1] = {
        text = "کریپتوگرافی",
        help_text = "فعال: " .. tostring(Backend.name),
        callback = function()
            UI.info("در حال اجرا: " .. tostring(Backend.name) .. "\n"
                .. "سریع‌ترین مسیری که روی این دستگاه پیدا شده استفاده می‌شود؛"
                .. " اگر libcrypto نباشد، AES و ChaCha20 خالص‌نویس‌شده در Lua اجرا می‌شوند.", 8)
        end,
    }

    return rows
end

--------------------------------------------------------------- the tree

--@param menu_items table KOReader's menu table; we claim `taaghche`
--
-- A separator is a **field on the item the line goes under** — not the one below
-- the gap, and not a row of its own.  Two places agree on this:
--
--   touchmenu.lua:720  inserts the row first and the line after it:
--       table.insert(self.item_group, item_tmp)
--       table.insert(self.item_group, item.separator and self.split_line or self.split_span)
--   menusorter.lua:87  when it meets a separator it steps its index *back* and
--       marks the previous item:
--       new_index = new_index - 1
--       if new_index > 0 then menu_table[order_id][new_index].separator = true end
--
-- Marking the item *below* the gap puts every line one row too high.  And a bare
-- `{separator = true}` entry is a text-less row — an empty bar, which is what
-- three of them were.  (`widget/menu.lua` has no separator handling at all, so
-- this works only because the main menu is a TouchMenu.)
--
-- Order, top to bottom: signing in first (nothing downloads without a session,
-- and the entry turns into خروج once there is one), then the two things that need
-- no network to explain, then the four browse pages, then the two sort pickers,
-- then settings.
function M.addToMainMenu(plugin, menu_items)
    -- Only from the file browser; inside the reader the menu is the reader's.
    if plugin.ui and plugin.ui.view then return end

    local sub = {}
    -- Only a default: an entry that already says keep_menu_open = false keeps it.
    local function add(entry)
        if entry.keep_menu_open == nil then entry.keep_menu_open = true end
        sub[#sub + 1] = entry
        return entry
    end

    --- A rule under this row.
    local function rule(entry)
        entry.separator = true
        return entry
    end

    ---------------------------------------------------------- ورود

    rule(add{
        text_func = function()
            if Config.isSignedIn() then return "خروج از طاقچه" end
            return "ورود به طاقچه"
        end,
        help_text_func = function()
            if Config.isSignedIn() then
                return Config.get("contact")
            end
            return "برای دانلود کتاب باید وارد شوید"
        end,
        callback = function()
            if Config.isSignedIn() then
                UI.confirm("خارج شوید؟", "خروج", "بی‌خیال", function() Login.logout() end)
            else
                plugin:loginDialog()
            end
        end,
    })

    ---------------------------------------------------------- جستجو و کتابخانه

    add{
        text = "جستجو",
        callback = function() Search.dialog(plugin) end,
    }


    -- The site's four tabs, in its own order.  The parent entry names the tab you
    -- were last on, so the menu says where you left off without opening anything.
    rule(add{
        text = "کتاب‌های من",
        help_text_func = function()
            for _, tab in ipairs(Library.tabs()) do
                if tab.key == Library.current() then return tab.title end
            end
            return nil
        end,
        keep_menu_open = false,
        sub_item_table_func = function() return Library.tabMenu(plugin) end,
    })

    ---------------------------------------------------------- دسته‌ها

    for _, preset in ipairs(Browse.presets()) do
        add{
            text = preset.title,
            callback = function() Browse.run(plugin, preset.key) end,
        }
    end

    -- Dynamic categories & subcategories fetched from Taaghche (`/v2/categories`).
    rule(add{
        text = "دسته‌بندی‌ها",
        keep_menu_open = false,
        sub_item_table_func = function(touch_menu) return Browse.categoryMenu(plugin, touch_menu) end,
    })

    add{
        text = "ترتیب جستجو",
        keep_menu_open = false,
        sub_item_table_func = function(touch_menu) return Search.sortMenu(plugin, touch_menu) end,
    }

    rule(add{
        text = "ترتیب دسته‌ها",
        keep_menu_open = false,
        sub_item_table_func = function(touch_menu) return Browse.orderMenu(plugin, touch_menu) end,
    })

    ---------------------------------------------------------- تنظیمات

    add{
        text = "تنظیمات",
        keep_menu_open = false,
        sub_item_table_func = function(touch_menu) return settingsMenu(plugin, touch_menu) end,
    }

    menu_items.taaghche = {
        text = "طاقچه",
        sorting_hint = "search",
        keep_menu_open = true,
        callback = function() Search.dialog(plugin) end,
        sub_item_table = sub,
    }

    return menu_items
end

return M
