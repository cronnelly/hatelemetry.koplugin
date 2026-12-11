--- hatelemetry.koplugin
-- Pushes KOReader reading + device telemetry to Home Assistant's KOReader integration
-- (a webhook) and applies the commands that come back.

local _ = require("gettext")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Device = require("device")
local powerd = Device:getPowerDevice()
local NetworkMgr = require("ui/network/manager")
local logger = require("logger")

local Snapshot = require("snapshot")
local HAWebhook = require("ha_webhook")
local Commands = require("commands")
local PluginUpdates = require("plugin_updates")
local RtProto = require("rt_proto")
local Realtime = require("realtime")

-- Where the last plugin-update check is kept: { attempted_at, checked_at, result }.
local UPDATES_KEY = "hatelemetry_plugin_updates"

-- KOReader version module (guarded: keeps the plugin loadable if it is ever absent).
local ok_ver, Version = pcall(require, "version")

-- Prefer a local debug config during development; fall back to ha_config.lua.
local ok, ha_config = pcall(require, "ha_debug_config")
if not ok then
    ha_config = require("ha_config")
end

local HATelemetry = WidgetContainer:extend{
    name = "hatelemetry",
    is_doc_only = false,
}

HATelemetry.default_settings = {
    enabled = true,      -- check in on sleep/wake and open/close; the menu switches it off
    loop_enabled = true, -- and on the timed loop while awake
    interval = 300,   -- periodic push interval (s) while awake
    resume_delay = 8, -- wait after wake for WiFi (s)
    updates_check_days = 3, -- online plugin-update check, where AppStore is installed
}

function HATelemetry:loadSettings()
    local saved = G_reader_settings:readSetting("hatelemetry") or {}
    self.settings = {}
    for k, default in pairs(self.default_settings) do
        -- Not "saved[k] or default": a saved false must stay false now that defaults are true.
        if saved[k] ~= nil then self.settings[k] = saved[k] else self.settings[k] = default end
    end
end

--- Days between online plugin-update checks: 1 to 30, the default for anything else.
function HATelemetry:updatesCheckDays()
    local days = tonumber(self.settings.updates_check_days)
    if not days or days < 1 or days > 30 then return self.default_settings.updates_check_days end
    return math.floor(days)
end

function HATelemetry:saveSettings()
    G_reader_settings:saveSetting("hatelemetry", self.settings)
    G_reader_settings:flush()
end

function HATelemetry:init()
    self.ui.menu:registerToMainMenu(self)
    self:loadSettings()
    HATelemetry._current = self -- KOReader makes a new one when a book opens or closes

    if not HATelemetry._initialized then
        HATelemetry._initialized = true
        if self.settings.loop_enabled then
            self:pushLoop(true)
        end
        if self.settings.enabled then
            self:push(true)
        end
    end
end

--- Track current page (fires in ReaderUI on open and on each page turn).
function HATelemetry:onPageUpdate(pageno)
    self.cur_page = pageno
end

--- Build a telemetry snapshot from current runtime state.
-- reading_override: force the "reading" flag (e.g. false on suspend).
function HATelemetry:collect(reading_override)
    local koreader_version
    if ok_ver and Version then
        local ok_v, v = pcall(function() return Version:getCurrentRevision() end)
        if ok_v and v then koreader_version = tostring(v) end
    end
    local snap = Snapshot.collect{
        device = Device,
        powerd = powerd,
        network = NetworkMgr,
        ui = self.ui,
        cur_page = self.cur_page,
        koreader_version = koreader_version,
    }
    if reading_override ~= nil then
        snap.reading = reading_override
    end
    -- Only while AppStore is installed: without it the saved result just goes stale.
    if self.ui and self.ui.appstore then
        PluginUpdates.add_to_snapshot(snap, G_reader_settings:readSetting(UPDATES_KEY))
    end
    -- How the realtime link is held at this moment. Home Assistant can't see a reader
    -- leave through a proxy, so the reader says it.
    local ok_how, how = pcall(Realtime.transport)
    if ok_how then snap.realtime = how end
    return snap
end

--- Asks the AppStore plugin, in a child process, which installed plugins have an
-- update waiting. The result is saved and goes out with every later check-in, and at
-- once when it changed. Online when a check is due (every few days, set in the menu)
-- or forced. Otherwise, while something is pending, without network now and then:
-- AppStore compares what is
-- installed with what the last online check found, so an installed update shows soon.
-- Returns started(boolean), and a reason when it did not start and was forced.
function HATelemetry:checkPluginUpdates(force)
    if HATelemetry._updates_check then return false, "A check is already running." end
    local appstore = self.ui and self.ui.appstore
    if not appstore then return false, "The AppStore plugin is not installed." end
    local saved = G_reader_settings:readSetting(UPDATES_KEY) or {}
    local now = os.time()
    local cached -- set: look without network
    if not force and not PluginUpdates.due(saved, now, self:updatesCheckDays() * 24 * 3600) then
        if not PluginUpdates.recheck_due(saved, HATelemetry._rechecked_at, now) then return false end
        cached = saved.remote
    else
        -- Recorded before the child starts: a check that dies is not tried again at once.
        saved.attempted_at = now
        G_reader_settings:saveSetting(UPDATES_KEY, saved)
        G_reader_settings:flush()
    end
    HATelemetry._rechecked_at = now

    local deps = {
        appstore = appstore,
        cached = cached,
        ffiutil = require("ffi/util"),
        json = require("rapidjson"),
        now = os.time,
        schedule = function(seconds, fn) UIManager:scheduleIn(seconds, fn) end,
    }
    local handle, err = PluginUpdates.run(deps, function(result, reason, remote)
        HATelemetry._updates_check = nil
        if not result then
            logger.info("[HATelemetry]: plugin update check failed -", reason)
            return
        end
        local changed = PluginUpdates.apply(saved, result, os.time(), not cached and (remote or {}) or nil)
        if cached and not changed then return end
        G_reader_settings:saveSetting(UPDATES_KEY, saved)
        G_reader_settings:flush()
        if cached then
            logger.info("[HATelemetry]: plugin updates:", saved.result.count, "pending now (no network used)")
        else
            logger.info("[HATelemetry]: plugin updates:", result.count, "pending,",
                result.checked, "checked,", result.failed, "failed")
        end
        -- Tell Home Assistant now, when something changed or the check was asked for.
        -- Through the plugin alive now, which may not be `self`.
        local current = HATelemetry._current
        local settings = (changed or force) and current and current.settings
        if settings and (settings.enabled or settings.loop_enabled) then
            local ok_push, push_err = pcall(current.push, current, true)
            if not ok_push then logger.info("[HATelemetry]: check-in after the check -", push_err) end
        end
    end)
    if not handle then
        logger.info("[HATelemetry]: plugin update check did not start -", err)
        return false, "Could not start the check: " .. tostring(err)
    end
    HATelemetry._updates_check = { handle = handle, deps = deps }
    return true
end

--- Constrói as dependências usadas para aplicar comandos no Kindle.
function HATelemetry:commandDeps()
    return {
        powerd = powerd,
        network = NetworkMgr,
        show_message = function(text, timeout)
            local msg = InfoMessage:new{ text = text }
            UIManager:show(msg)
            if tonumber(timeout) then
                UIManager:scheduleIn(tonumber(timeout), function() UIManager:close(msg) end)
            end
        end,
        request_sync = function() self:confirmSoon() end,
        turn_page = function(rel)
            if not self.ui then return end
            self.ui:handleEvent(Event:new("GotoViewRel", rel))
            -- A page turned from Home Assistant is somebody reading: tell KOReader's
            -- sleep and dimming timers what a touch on the screen tells them. Page
            -- turns only: a frontlight automation must not keep a reader awake.
            if self.ui.document and UIManager.event_hook then
                pcall(UIManager.event_hook.execute, UIManager.event_hook, "InputEvent")
            end
        end,
        goto_page = function(n)
            if self.ui then self.ui:handleEvent(Event:new("GotoPage", n)) end
        end,
        refresh = function()
            UIManager:setDirty("all", "full")
        end,
        goto_chapter = function(rel)
            local ui = self.ui
            if not ui or not ui.toc then return end
            local cur = self.cur_page
            if cur == nil and ui.view and ui.view.state then cur = ui.view.state.page end
            if not cur then return end
            local target
            if rel >= 0 then
                target = ui.toc:getNextChapter(cur)
            else
                target = ui.toc:getPreviousChapter(cur)
            end
            if target then ui:handleEvent(Event:new("GotoPage", target)) end
        end,
        toggle_bookmark = function()
            if self.ui then self.ui:handleEvent(Event:new("ToggleBookmark")) end
        end,
        set_dark_mode = function(on)
            local cur = G_reader_settings:isTrue("night_mode")
            if on ~= cur then
                UIManager:broadcastEvent(Event:new("ToggleNightMode"))
            end
        end,
        suspend = function()
            UIManager:suspend()
        end,
        restart = function()
            UIManager:broadcastEvent(Event:new("Restart"))
        end,
        check_plugin_updates = function()
            local started, reason = self:checkPluginUpdates(true)
            if not started then
                logger.info("[HATelemetry]: plugin update check asked for by Home Assistant -", reason)
            end
        end,
    }
end

--- One check-in: sends the snapshot to Home Assistant and applies the commands that
-- come back. The timer, the sleep/wake events and "Test connection" all go through
-- here. Returns ok(boolean), err(string|nil).
function HATelemetry:push(reading)
    local ok_cfg, cfg_err = HAWebhook.validate(ha_config)
    if not ok_cfg then
        if not self._config_logged then
            logger.info("[HATelemetry]: ha_config.lua -", cfg_err)
            self._config_logged = true
        end
        return false, "Config error: " .. cfg_err
    end

    if not NetworkMgr:isConnected() then
        if not self._offline_logged then
            logger.info("[HATelemetry]: sem rede, pulando envio")
            self._offline_logged = true
        end
        return false, "No network connection"
    end
    self._offline_logged = false

    local ok_post, commands, err, _, offer = HAWebhook.post(ha_config, self:collect(reading))
    if not ok_post then
        logger.info("[HATelemetry]: webhook falhou -", err)
        return false, err
    end
    HATelemetry._last_ok = os.time()
    -- Not on the way to sleep: that check-in's reply offers the link too.
    if reading ~= false then self:realtimeLink(offer) end
    if commands and #commands > 0 then
        local shown = Commands.apply_all(commands, self:commandDeps())
        if shown and reading ~= false then self:confirmSoon() end
    elseif reading ~= false then
        -- Not on the way to sleep, and not when a command (restart, suspend) may be
        -- about to end this process. Guarded: this must never fail a check-in.
        local ok_check, check_err = pcall(self.checkPluginUpdates, self)
        if not ok_check then
            logger.info("[HATelemetry]: plugin update check -", check_err)
        end
    end
    return true, nil
end

--- Home Assistant shows what the reader last said, and the check-in that fetched a
-- command said it before the command was applied: say it again, once, shortly after.
-- Counted with the ring check-ins, so that commands which keep coming can't make this
-- loop; past that budget the next timed check-in says it.
function HATelemetry:confirmSoon()
    UIManager:unschedule(HATelemetry.confirm)
    local times = HATelemetry._ring_times or {}
    HATelemetry._ring_times = times
    local now = os.time()
    if RtProto.next_allowed(times, now) > now + RtProto.MIN_GAP then return end
    UIManager:scheduleIn(0.5, HATelemetry.confirm)
end

function HATelemetry.confirm()
    local self = HATelemetry._current
    if not self or not self.settings.enabled or HATelemetry._asleep then return end
    table.insert(HATelemetry._ring_times, os.time())
    self:push(true)
end

-- Realtime link ------------------------------------------------------------
-- Home Assistant may offer, in a check-in's reply, a connection the reader holds open
-- and over which it "rings" when commands are waiting; the reader then checks in at
-- once. Switched on and off in Home Assistant, per reader. See realtime.lua.

--- After a check-in: holds the link if the reply offered it, drops it otherwise.
-- Guarded: this must never fail a check-in.
function HATelemetry:realtimeLink(offer)
    local ok, err = pcall(function()
        offer = RtProto.offer(offer)
        if not (offer and self.settings.enabled and not HATelemetry._asleep
                and Realtime.supported()) then
            return Realtime.stop()
        end
        local _, why = Realtime.hold(offer.heartbeat, self.path or "plugins/hatelemetry.koplugin",
            HATelemetry.onRing, os.time(), offer.wait)
        if why then logger.info("[HATelemetry]: realtime link -", why) end
    end)
    if not ok then logger.info("[HATelemetry]: realtime link -", err) end
end

--- Home Assistant rang. Called from KOReader's input loop, so it only sets a time:
-- at once, or later when rings come faster than check-ins may. Never dropped: Home
-- Assistant rings once for the commands that wait.
function HATelemetry.onRing()
    local self = HATelemetry._current
    if not self or not self.settings.enabled or HATelemetry._asleep then return end
    if HATelemetry._ring_waiting then return end
    HATelemetry._ring_waiting = true
    HATelemetry._ring_times = HATelemetry._ring_times or {}
    local now = os.time()
    UIManager:scheduleIn(RtProto.next_allowed(HATelemetry._ring_times, now) - now,
        HATelemetry.ringCheckIn)
end

function HATelemetry.ringCheckIn()
    HATelemetry._ring_waiting = false
    local self = HATelemetry._current
    if not self or not self.settings.enabled or HATelemetry._asleep then return end
    table.insert(HATelemetry._ring_times, os.time())
    self:push(true)
end

--- Periodic push loop that reschedules itself while awake.
function HATelemetry:pushLoop(skip_first)
    -- KOReader makes a new plugin object when a book opens or closes. The loop may have
    -- been started on an earlier one, which no longer sees the book.
    self = HATelemetry._current or self
    if not self.settings.loop_enabled then return end
    if not skip_first then
        self:push(true)
    end
    UIManager:scheduleIn(self.settings.interval, self.pushLoop, self)
end

-- Lifecycle events --------------------------------------------------------

function HATelemetry:onReaderReady()
    if self.settings.enabled then self:push(true) end
end

function HATelemetry:onCloseDocument()
    if self.settings.enabled then self:push(true) end
end

function HATelemetry:onSuspend()
    HATelemetry._asleep = true
    Realtime.stop() -- before the check-in below, whose reply would offer it again
    local check = HATelemetry._updates_check
    if check then -- its network goes away with the reader's
        PluginUpdates.stop(check.deps, check.handle, "the reader went to sleep")
    end
    if self.settings.loop_enabled then
        UIManager:unschedule(self.pushLoop)
    end
    if self.settings.enabled then
        UIManager:unschedule(HATelemetry.pushAfterWake) -- cancel any delayed "on"
        UIManager:unschedule(HATelemetry.confirm)
        self:push(false)
    end
end

function HATelemetry:onResume()
    HATelemetry._asleep = false
    if self.settings.loop_enabled then
        self:pushLoop(true)
    end
    if self.settings.enabled then
        -- wait for WiFi to reconnect, then push "on"
        UIManager:scheduleIn(self.settings.resume_delay, HATelemetry.pushAfterWake, 20)
    end
end

--- The check-in after a wake. WiFi may need longer than the delay: while there is no
-- network yet (which is known at once, nothing waits), look again every 3 seconds.
function HATelemetry.pushAfterWake(tries)
    local self = HATelemetry._current
    if not self or not self.settings.enabled or HATelemetry._asleep then return end
    local ok, err = self:push(true)
    if ok or tries <= 0 then return end
    if err == "No network connection" or tostring(err):lower():find("unreachable", 1, true) then
        UIManager:scheduleIn(3, HATelemetry.pushAfterWake, tries - 1)
    end
end

--- The network is up (at start, or some time after a wake): check in now, which also
-- brings the realtime link back, and don't wait for the timer.
function HATelemetry:onNetworkConnected()
    if not self.settings.enabled or HATelemetry._asleep then return end
    if os.time() - (HATelemetry._last_ok or 0) < 10 then return end -- one just went through
    UIManager:unschedule(HATelemetry.pushAfterWake)
    UIManager:scheduleIn(1, HATelemetry.pushAfterWake, 0)
end

function HATelemetry:onNetworkDisconnected()
    Realtime.stop()
end

function HATelemetry:addToMainMenu(menu_items)
    local sub = {}

    table.insert(sub, {
        text = "Send telemetry on sleep/wake & open/close",
        checked_func = function() return self.settings.enabled end,
        callback = function()
            self.settings.enabled = not self.settings.enabled
            if not self.settings.enabled and self.settings.loop_enabled then
                self.settings.loop_enabled = false
                UIManager:unschedule(self.pushLoop)
            end
            self:saveSettings()
            if not self.settings.enabled then Realtime.stop() end
            self:push(self.settings.enabled and true or false)
        end,
    })

    table.insert(sub, {
        text = "Periodic updates while awake",
        separator = true,
        enabled_func = function() return self.settings.enabled end,
        checked_func = function() return self.settings.loop_enabled end,
        callback = function()
            self.settings.loop_enabled = not self.settings.loop_enabled
            self:saveSettings()
            if self.settings.loop_enabled then
                self:pushLoop(true)
            else
                UIManager:unschedule(self.pushLoop)
            end
        end,
    })

    table.insert(sub, {
        text_func = function()
            return string.format("Update interval (s): %d", self.settings.interval)
        end,
        separator = true,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local dialog
            dialog = InputDialog:new{
                title = "Set update interval (seconds)",
                input = tostring(self.settings.interval),
                input_type = "number",
                buttons = {{
                    { text = _("Cancel"), id = "close",
                      callback = function() UIManager:close(dialog) end },
                    { text = _("Set"), is_enter_default = true,
                      callback = function()
                          local v = tonumber(dialog:getInputText())
                          if v and v > 0 then
                              self.settings.interval = v
                              self:saveSettings()
                              if self.settings.loop_enabled then
                                  UIManager:unschedule(self.pushLoop)
                                  self:pushLoop(true)
                              end
                              touchmenu_instance:updateItems()
                          end
                          UIManager:close(dialog)
                      end },
                }},
            }
            UIManager:show(dialog)
            dialog:onShowKeyboard()
        end,
    })

    table.insert(sub, {
        text = "Test connection",
        keep_menu_open = true,
        callback = function()
            -- A real check-in, the one the timer sends: Home Assistant gets the full
            -- snapshot, and commands waiting there are applied.
            local ok_push, err = self:push(true)
            UIManager:show(InfoMessage:new{
                text = ok_push and "Success: Home Assistant accepted the check-in."
                    or "Failure:\n" .. tostring(err),
            })
        end,
    })

    table.insert(sub, {
        text_func = function()
            local saved = G_reader_settings:readSetting(UPDATES_KEY)
            local result = type(saved) == "table" and PluginUpdates.sanitize(saved.result)
            if not result then return "Check plugin updates" end
            return string.format("Check plugin updates (last: %d pending)", result.count)
        end,
        enabled_func = function() return self.ui ~= nil and self.ui.appstore ~= nil end,
        keep_menu_open = true,
        callback = function()
            local started, reason = self:checkPluginUpdates(true)
            UIManager:show(InfoMessage:new{
                text = started and "Checking in the background. The result goes to Home"
                    .. " Assistant with the next check-in after it finishes."
                    or tostring(reason),
            })
        end,
    })

    table.insert(sub, {
        text_func = function()
            return string.format("Plugin update check every (days): %d", self:updatesCheckDays())
        end,
        enabled_func = function() return self.ui ~= nil and self.ui.appstore ~= nil end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local dialog
            dialog = InputDialog:new{
                title = "Check plugin updates online every (days, 1 to 30)",
                input = tostring(self:updatesCheckDays()),
                input_type = "number",
                buttons = {{
                    { text = _("Cancel"), id = "close",
                      callback = function() UIManager:close(dialog) end },
                    { text = _("Set"), is_enter_default = true,
                      callback = function()
                          local v = tonumber(dialog:getInputText())
                          if v and v >= 1 and v <= 30 then
                              self.settings.updates_check_days = math.floor(v)
                              self:saveSettings()
                              touchmenu_instance:updateItems()
                          end
                          UIManager:close(dialog)
                      end },
                }},
            }
            UIManager:show(dialog)
            dialog:onShowKeyboard()
        end,
    })

    table.insert(sub, {
        text = "Show current snapshot",
        keep_menu_open = true,
        callback = function()
            local snap = self:collect()
            local keys = {
                "reading", "device_model", "battery_level", "is_charging", "frontlight",
                "wifi_connected", "book_title", "book_author", "current_page", "total_pages",
                "progress_percent", "chapter", "reading_time_today_min", "pages_read_today",
                "session_time_min", "reading_speed_pph", "last_seen",
            }
            local lines = {}
            for _, k in ipairs(keys) do
                lines[#lines + 1] = string.format("%s: %s", k, tostring(snap[k]))
            end
            UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
        end,
    })

    menu_items.hatelemetry = {
        text = "\u{ECF5} HA Telemetry",
        sorting_hint = "tools",
        sub_item_table = sub,
    }
end

return HATelemetry
