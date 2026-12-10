--[[--
Two ways to not freeze the reader.

`Async.run` puts the task in a coroutine and resumes it on the next tick, so a
loading message gets painted *before* the request blocks.  The task still blocks
the process — but the user sees something, which on e-ink is most of the point.

`Async.cancellable` is the same thing over KOReader's Trapper: the task runs in a
**forked child** and the parent yields while it waits, so a tap dismisses it.
That matters for the calls that take seconds — a page of browse results, a book's
details, and above all a download, where the child writes bytes to a file the
parent can watch for progress.

The child's return values travel through a pipe, so they must be plain data: no
functions, no cdata, no widgets.  Every API result here already is.

@module taaghche.async
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local logger = require("_core.log")

local M = {}

--- Run `task` on the next tick, in-process.
--@param task function
--@param on_success function(result)
--@param on_error function(err)
--@param loading_text string|nil shown while it runs
function M.run(task, on_success, on_error, loading_text)
    local loading
    if loading_text then
        loading = InfoMessage:new{ text = loading_text }
        UIManager:show(loading)
    end

    local co = coroutine.create(function()
        local ok, res = pcall(task)
        return { ok = ok, res = res }
    end)

    local function finish(r)
        if loading then
            UIManager:close(loading)
            loading = nil
        end
        if not r.ok then
            logger.err("async: task raised —", tostring(r.res))
            if on_error then on_error(r.res) else error(r.res) end
        elseif on_success then
            on_success(r.res)
        end
    end

    local function step()
        local resumed, r = coroutine.resume(co)
        if not resumed then
            finish({ ok = false, res = r })
            return
        end
        if coroutine.status(co) == "dead" then
            finish(r)
        else
            UIManager:nextTick(step)
        end
    end

    -- nextTick, not an immediate resume: that is what lets the loading message
    -- reach the screen before the socket blocks.
    UIManager:nextTick(step)
end

--- Run `task` in a forked child; a tap dismisses it.
--@param opts string|table  a loading message, or `{ text = "…" }`
--
-- **The coroutine is `Trapper:wrap`'s, and nobody else resumes it.**  This is the
-- whole subtlety, and getting it wrong cost a hung login on a real device.
--
-- `dismissableRunInSubprocess` polls the child with `UIManager:scheduleIn` and
-- feeds each poll through `coroutine.yield()`:
--
--     local go_on_func = function() coroutine.resume(_coroutine, true) end
--     UIManager:scheduleIn(check_interval_sec, go_on_func)
--     local go_on = coroutine.yield()
--     if not go_on then  -- the dismiss_callback resumed us
--
-- The version of this that drove the coroutine from `UIManager:nextTick` looked
-- right and was not: the first resume started the task, the second one — scheduled
-- because the coroutine was still alive — arrived while Trapper was inside that
-- `yield`, and handed it **nil**.  Trapper reads a nil as "the trap widget was
-- dismissed", so it SIGKILLed the child, returned `completed = false`, and this
-- function called `on_cancel`, which a login does not pass.  The request died
-- microseconds after it started, the trap widget went away, and nothing happened.
--
-- `Trapper:wrap` resumes **once** and then leaves the coroutine entirely to
-- Trapper's own scheduling.  It also wraps the body in an xpcall with a traceback,
-- because an error inside a coroutine otherwise aborts it silently.
function M.cancellable(task, on_success, on_error, on_cancel, opts)
    local Trapper = require("ui/trapper")
    opts = (type(opts) == "table") and opts or { text = opts }

    local loading
    if opts.text then
        loading = InfoMessage:new{ text = opts.text }
        UIManager:show(loading)
    end

    local function deliver(fn, ...)
        if loading then
            UIManager:close(loading)
            loading = nil
        end
        if fn then fn(...) end
    end

    local function deliverResult(ok, res)
        -- **A task that returns `{error = "…"}` has failed, whatever the child
        -- said.**  Every endpoint wrapper here returns that shape instead of
        -- raising, so without this check a failed login is delivered to
        -- `on_success` as `info = {error = "…"}` — `info.session` is nil, the
        -- session is stored as nil, "logged in" is announced, and the caller's
        -- resume runs straight back into the login.  Pass the full `res` table
        -- as the second arg so callers can still inspect structured fields
        -- (`payment_url`, `auth_expired`).
        if ok then
            if type(res) == "table" and res.error then
                logger.err("async: task reported an error —", tostring(res.error))
                deliver(on_error, res.error, res)
            else
                deliver(on_success, res)
            end
        else
            logger.err("async: task raised —", tostring(res))
            deliver(on_error, res)
        end
    end

    Trapper:wrap(function()
        -- The child's return values travel through a pipe, so the envelope is
        -- plain data and the pcall lives in here: an error in the child kills the
        -- child, and the parent would only see an empty pipe.
        local child = function()
            local ok, res = pcall(task)
            return { ok = ok, res = res }
        end

        -- `completed = false` means "dismissed" *or* "the fork never started".
        -- A dismissal cannot happen without at least one yield, so a tick that has
        -- already run tells the two apart.
        local yielded = false
        UIManager:nextTick(function() yielded = true end)

        -- `false`: an invisible trap that swallows the dismissing tap, so the
        -- loading message (or a download's progress dialog) stays on screen.
        local completed, envelope = Trapper:dismissableRunInSubprocess(child, false)

        if not completed then
            if yielded then
                logger.dbg("async: cancelled by the user")
                if on_cancel then deliver(on_cancel) else deliver(on_error, "لغو شد.") end
            else
                -- The fork failed, so nothing was ever sent.  Run it here instead
                -- and accept the block, rather than losing the request.
                logger.warn("async: fork failed — running in-process")
                UIManager:forceRePaint()
                local ok, res = pcall(task)
                deliverResult(ok, res)
            end
            return
        end

        if type(envelope) ~= "table" then
            -- The child finished but its answer did not survive the pipe.
            logger.err("async: no usable result from the child")
            deliver(on_error, "پاسخی از فرزند نرسید.")
            return
        end

        deliverResult(envelope.ok, envelope.res)
    end)
end

--- Run a batch of small tasks (cover fetches) in one child, in order.
function M.cancellableBatch(tasks, on_done, loading_text)
    return M.cancellable(function()
        local results = {}
        for i, t in ipairs(tasks) do
            local ok, res = pcall(t)
            results[i] = { ok = ok, res = res }
        end
        return results
    end, on_done, function(err) logger.err("async: batch failed", tostring(err)) end,
    nil, loading_text)
end

return M