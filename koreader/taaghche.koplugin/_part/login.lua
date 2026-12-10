--[[--
Signing in.

Two fields, one request, and the only gate in the plugin: without a session,
browse and search work fine but `order/book` — and therefore every download —
does not.

**The path is the whole trick.**  `/v4/auth/login-with-password` mints a JWT with
`op:"Android"`; `/v4/site/auth/login-with-password` mints `op:"Site"` from an
identical body.  A Site session authenticates everywhere and hands back
`indexData:""` forever, so every download dies at step 2 with nothing to decrypt
it.  `Api.login` takes the Android path and there is deliberately no setting.

The credentials stay in plaintext in `config.lua` on purpose: the login body needs
`password` as a SHA-1 hex **and** `plainPassword`, so a hashed-only store would
mean re-typing every time the session expires.

@module taaghche.part.login
]]

local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")

local Config = require("_core.config")
local Api = require("_core.api")
local Async = require("_core.async")
local UI = require("_core.ui")
local logger = require("_core.log")

local M = {}

--- The login dialog.  Called through `plugin:loginDialog(on_done)`.
--@param on_done function(contact, password) when the user submits
function M.dialog(plugin, on_done)
    local contact = Config.get("contact") or ""
    local dialog

    dialog = MultiInputDialog:new{
        title = "ورود به طاقچه",
        fields = {
            {
                description = "شماره‌ی موبایل یا ایمیل",
                text = contact,
                hint = "09123456789",
                allow_newline = false,
            },
            {
                description = "رمز عبور",
                text = "",
                hint = "••••••••",
                text_type = "password",
                allow_newline = false,
            },
        },
        buttons = {
            {
                {
                    text = "بی‌خیال",
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = "ورود",
                    is_enter_default = true,
                    callback = function()
                        local c, p = unpack(dialog:getFields())
                        c = (c or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        p = p or ""
                        if c == "" or p == "" then
                            UI.info("هر دو خانه را پر کنید.")
                            return
                        end
                        UIManager:close(dialog)
                        on_done(c, p)
                    end,
                },
            },
        },
        input_face = require("ui/font"):getFace("smallinfofont"),
        width = math.floor(require("device").screen:getWidth() * 0.9),
        height = math.floor(require("device").screen:getHeight() * 0.35),
    }

    -- Both fields are deliberately left-to-right.  A contact is a phone number or
    -- an address and a password is a run of dots; forcing para_direction_rtl on
    -- them made the caret and the dots run the wrong way for no reason — the
    -- *descriptions* above are Persian and KOReader shapes those on their own.
    --
    -- `allow_newline = false` is what makes Enter submit: MultiInputDialog passes
    -- `not field.allow_newline and self.enter_callback` to each InputText
    -- (multiinputdialog.lua:159), and InputDialog's enter handler fires the button
    -- marked `is_enter_default` (inputdialog.lua:354).

    UIManager:show(dialog)
    dialog:onShowKeyboard()
    return dialog
end

--- Sign in, then hand the session back.  Re-runs itself once the network is up.
--@param on_success function(account_id)|nil
function M.login(plugin, contact, password, on_success)
    -- Before the network gate, not after.  `willRerunWhenOnline` can drop the
    -- callback entirely — when `isOnline()` is false but `isConnected()` is true it
    -- calls `beforeWifiAction()` with no argument (manager.lua), and the resume
    -- never comes back.  The credentials are known-good the moment they are typed,
    -- so they are saved whether or not this attempt goes anywhere.
    Config.setCredentials(contact, password)

    -- The gate wraps the *request*, not `M.login` itself — a gated function that
    -- gates again overflows the stack when we are already online.
    plugin:whenOnline(function()
        M.attempt(plugin, contact, password, on_success)
    end)
end

--- The request.  Never gates: `whenOnline` has already run by the time this is
--- called, from here or from `onNetworkConnected`.
function M.attempt(plugin, contact, password, on_success)
    Async.cancellable(function()
        local info, err = Api.login(contact, password, 40)
        if not info then return { error = err } end
        return info
    end, function(info)
        Config.setSession(info.session, info.account_id)
        logger.dbg("login: ok, account", tostring(info.account_id))
        UI.info("وارد شدید.", 2)
        if on_success then on_success(info) end
    end, function(err)
        logger.err("login:", tostring(err))
        UI.err("ورود ناموفق: " .. tostring(err))
    end, nil, "در حال ورود…")
end

--- Sign out.  The contact stays; only the session goes.
function M.logout()
    Config.clearSession()
    UI.info("خارج شدید.", 2)
end

return M