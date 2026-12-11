-- Loads main.lua with stand-ins for KOReader's modules and drives "Test connection".
-- Nothing else covers main.lua, and a main.lua that fails to load on a reader can't
-- be undone from Home Assistant.

describe("main.lua", function()
    local shown, dirty, logged, scheduled, store = {}, 0, {}, {}, {}
    local typed -- what the next input dialog's text field holds
    local connected = true
    local cfg = { host = "ha.example.com", port = 443, https = true, webhook_id = "abc123",
        token = "left over from REST mode" }
    -- This reader has the timed loop switched off (it is on by default).
    local saved_settings = { entity_prefix = "old_rest_prefix", enabled = true, loop_enabled = false,
        interval = 120 }

    local UIManager = {
        show = function(_, widget) shown[#shown + 1] = widget end,
        close = function() end,
        scheduleIn = function(_, seconds, fn, ...)
            local args = { ... }
            scheduled[#scheduled + 1] = { seconds = seconds, task = fn,
                fn = function() return fn(unpack(args)) end }
        end,
        unschedule = function(_, fn)
            for i = #scheduled, 1, -1 do
                if scheduled[i].task == fn then table.remove(scheduled, i) end
            end
        end,
        setDirty = function() dirty = dirty + 1 end,
        suspend = function() end,
        broadcastEvent = function() end,
    }
    local powerd = {
        getCapacity = function() return 80 end,
        isCharging = function() return false end,
    }
    local stand_ins = {
        ["gettext"] = function(s) return s end,
        ["ui/uimanager"] = UIManager,
        ["ui/event"] = { new = function(_, name) return { name = name } end },
        ["ui/widget/inputdialog"] = { new = function(_, o)
            o.onShowKeyboard = function() end
            o.getInputText = function() return typed end
            return o
        end },
        ["ui/widget/infomessage"] = { new = function(_, o) return o end },
        ["ui/widget/container/widgetcontainer"] = {
            extend = function(self, o)
                o = o or {}
                o.__index = o
                self.__index = self
                return setmetatable(o, self)
            end,
        },
        ["device"] = {
            model = "TestReader",
            getPowerDevice = function() return powerd end,
            hasBattery = function() return true end,
            hasFrontlight = function() return false end,
            hasNaturalLight = function() return false end,
        },
        ["ui/network/manager"] = { isConnected = function() return connected end },
        ["logger"] = { info = function(...) logged[#logged + 1] = table.concat({ ... }, " ") end },
        ["version"] = { getCurrentRevision = function() return "v0000.00" end },
        ["ha_debug_config"] = cfg,
    }

    -- Stand-ins are in place only while main.lua loads: it keeps them as locals.
    local before = {}
    for name, value in pairs(stand_ins) do
        before[name] = package.loaded[name]
        package.loaded[name] = value
    end
    before.main = package.loaded.main
    package.loaded.main = nil
    local loaded, HATelemetry = pcall(require, "main")
    for name in pairs(stand_ins) do package.loaded[name] = before[name] end
    package.loaded.main = before.main

    local HAWebhook = require("ha_webhook")

    -- Runs fn with a fresh plugin, KOReader's settings global and a stubbed network post.
    local function run(reply, fn)
        shown, dirty, logged, scheduled, store = {}, 0, {}, {}, {}
        HATelemetry._updates_check = nil
        HATelemetry._rechecked_at = nil
        HATelemetry._asleep, HATelemetry._last_ok = nil, nil
        HATelemetry._ring_waiting, HATelemetry._ring_times = nil, nil
        local posts = {}
        local real_post, real_settings = HAWebhook.post, rawget(_G, "G_reader_settings")
        HAWebhook.post = function(_, snapshot)
            posts[#posts + 1] = snapshot
            return reply[1], reply[2], reply[3], reply[4], reply[5]
        end
        _G.G_reader_settings = {
            readSetting = function(_, key)
                if key == "hatelemetry" then return saved_settings end
                return store[key]
            end,
            saveSetting = function(_, key, value) store[key] = value end,
            flush = function() end,
            isTrue = function() return false end,
        }
        HATelemetry._initialized = true -- no check-in from init() itself
        local plugin = setmetatable(
            { ui = { menu = { registerToMainMenu = function() end } } }, HATelemetry)
        local ok, err = pcall(function()
            plugin:init()
            local menu = {}
            plugin:addToMainMenu(menu)
            fn(plugin, menu.hatelemetry.sub_item_table, posts)
        end)
        HAWebhook.post, _G.G_reader_settings = real_post, real_settings
        if not ok then error(err, 0) end
    end

    local function item(items, text)
        for _, entry in ipairs(items) do
            if entry.text == text then return entry end
        end
    end

    it("loads", function()
        assert.is_true(loaded)
    end)

    it("ignores an entity prefix saved by the REST mode and has no menu item for it", function()
        run({ true, {} }, function(plugin, items)
            assert.is_nil(plugin.settings.entity_prefix)
            assert.are.equal(120, plugin.settings.interval)
            for _, entry in ipairs(items) do
                local text = entry.text or entry.text_func()
                assert.is_nil(text:find("prefix", 1, true))
            end
        end)
    end)

    it("Test connection sends the normal check-in, applies the commands and says so", function()
        run({ true, { { type = "refresh" } } }, function(_, items, posts)
            item(items, "Test connection").callback()
            assert.are.equal(1, #posts)
            assert.is_true(posts[1].reading)
            assert.are.equal("TestReader", posts[1].device_model)
            assert.are.equal(80, posts[1].battery_level)
            assert.are.equal(1, dirty)
            assert.are.equal(1, #shown)
            assert.are.equal("Success: Home Assistant accepted the check-in.", shown[1].text)
        end)
    end)

    it("Test connection shows what Home Assistant answered when it refuses", function()
        run({ false, {}, "422 | not a valid value at 'battery_level'", "http" },
            function(_, items)
                item(items, "Test connection").callback()
                assert.are.equal("Failure:\n422 | not a valid value at 'battery_level'",
                    shown[1].text)
            end)
    end)

    it("Test connection reports a config error without sending anything", function()
        cfg.webhook_id = "ColeSeuWebhookIdAqui"
        local ok, err = pcall(run, { true, {} }, function(_, items, posts)
            item(items, "Test connection").callback()
            assert.are.equal(0, #posts)
            assert.are.equal("Failure:\nConfig error: webhook_id is not set", shown[1].text)
        end)
        cfg.webhook_id = "abc123"
        if not ok then error(err, 0) end
    end)

    it("Test connection reports no network without sending anything", function()
        connected = false
        local ok, err = pcall(run, { true, {} }, function(_, items, posts)
            item(items, "Test connection").callback()
            assert.are.equal(0, #posts)
            assert.are.equal("Failure:\nNo network connection", shown[1].text)
        end)
        connected = true
        if not ok then error(err, 0) end
    end)

    it("a timed check-in with no webhook_id neither throws nor logs every time", function()
        cfg.webhook_id = ""
        local ok, err = pcall(run, { true, {} }, function(plugin, _, posts)
            for _ = 1, 3 do
                local sent = plugin:push(true)
                assert.is_false(sent)
            end
            assert.are.equal(0, #posts)
            assert.are.equal(1, #logged)
            assert.are.equal(0, #shown)
        end)
        cfg.webhook_id = "abc123"
        if not ok then error(err, 0) end
    end)

    -- Plugin updates: main.lua's part is when a check starts and where its result goes.
    local Fakes = require("spec.plugin_updates_fakes")
    local UPDATES_KEY = "hatelemetry_plugin_updates"
    local CHECK_ITEM = "Check plugin updates"

    local function appstore()
        return Fakes.appstore({
            { dirname = "alpha.koplugin", name = "Alpha", version = "1.0", owner = "someone", repo = "alpha" },
            { dirname = "beta.koplugin", name = "Beta", version = "2.3", owner = "someone", repo = "beta" },
        }, {
            ["alpha.koplugin"] = { release = "v1.1", version = "1.1", ts = 1700000000 },
            ["beta.koplugin"] = { release = "v2.3", version = "2.3", ts = 1700000000 },
        })
    end

    -- main.lua asks for these two when a check starts, not when it loads.
    local function with_child_modules(ffiutil, fn)
        local names = { "ffi/util", "rapidjson", "luasettings" }
        local before = {}
        for _, name in ipairs(names) do before[name] = package.loaded[name] end
        package.loaded["ffi/util"] = ffiutil
        package.loaded["rapidjson"] = Fakes.json()
        package.loaded["luasettings"] = { flush = function() end }
        local ok, err = pcall(fn)
        for _, name in ipairs(names) do package.loaded[name] = before[name] end
        if not ok then error(err, 0) end
    end

    local function run_scheduled()
        local waiting = scheduled
        scheduled = {}
        for _, task in ipairs(waiting) do task.fn() end
    end

    local function check_item(items)
        for _, entry in ipairs(items) do
            if entry.text_func and entry.text_func():find(CHECK_ITEM, 1, true) then return entry end
        end
    end

    it("a check-in starts the plugin-update check when one is due, and its result is sent at once and with later check-ins", function()
        local ffiutil = Fakes.ffiutil()
        with_child_modules(ffiutil, function()
            run({ true, {} }, function(plugin, items, posts)
                plugin.ui.appstore = appstore()
                assert.is_true(plugin:push(true))
                assert.is_nil(posts[1].plugin_updates) -- nothing known yet
                assert.is_not_nil(store[UPDATES_KEY].attempted_at)
                assert.is_not_nil(HATelemetry._updates_check)
                run_scheduled()
                assert.is_nil(HATelemetry._updates_check)
                assert.are.equal(1, store[UPDATES_KEY].result.count)
                assert.are.equal(2, #posts) -- the result did not wait for the next check-in
                assert.are.equal(1, posts[2].plugin_updates)

                assert.is_true(plugin:push(true))
                assert.are.equal(1, posts[3].plugin_updates)
                assert.are.equal(2, posts[2].plugin_updates_checked)
                assert.are.equal(0, posts[2].plugin_updates_failed)
                assert.are.equal("Alpha", posts[2].plugin_update_list[1].name)
                assert.are.equal("v1.1", posts[2].plugin_update_list[1].available)
                -- and no second check: the next one is a week away
                assert.is_nil(HATelemetry._updates_check)
                assert.are.equal(0, #scheduled)
                assert.are.equal(CHECK_ITEM .. " (last: 1 pending)", check_item(items).text_func())
            end)
        end)
    end)

    it("without AppStore nothing starts, nothing is sent and the menu item is off", function()
        with_child_modules(Fakes.ffiutil({ fork_fails = true }), function()
            run({ true, {} }, function(plugin, items, posts)
                store[UPDATES_KEY] = { checked_at = 1800000000,
                    result = { count = 3, checked = 3, failed = 0, plugins = {} } }
                assert.is_true(plugin:push(true))
                assert.is_nil(posts[1].plugin_updates) -- a result from before AppStore was removed
                assert.is_nil(HATelemetry._updates_check)
                assert.is_false(check_item(items).enabled_func())
                check_item(items).callback()
                assert.are.equal("The AppStore plugin is not installed.", shown[1].text)
            end)
        end)
    end)

    it("no check starts on the way to sleep, or when commands came back", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin)
                plugin.ui.appstore = appstore()
                assert.is_true(plugin:push(false))
                assert.is_nil(store[UPDATES_KEY])
            end)
            run({ true, { { type = "refresh" } } }, function(plugin)
                plugin.ui.appstore = appstore()
                assert.is_true(plugin:push(true))
                assert.is_nil(store[UPDATES_KEY])
            end)
        end)
    end)

    it("a check that cannot start, or throws, never fails the check-in", function()
        with_child_modules(Fakes.ffiutil({ fork_fails = true }), function()
            run({ true, {} }, function(plugin, items)
                plugin.ui.appstore = appstore()
                item(items, "Test connection").callback()
                assert.are.equal("Success: Home Assistant accepted the check-in.", shown[1].text)
                assert.is_nil(HATelemetry._updates_check)
            end)
        end)
        with_child_modules({ runInSubProcess = function() error("boom") end }, function()
            run({ true, {} }, function(plugin)
                plugin.ui.appstore = appstore()
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
            end)
        end)
    end)

    it("the menu item checks now, even when no check is due, and only one at a time", function()
        local ffiutil = Fakes.ffiutil({ polls_until_done = 1 })
        with_child_modules(ffiutil, function()
            run({ true, {} }, function(plugin, items)
                plugin.ui.appstore = appstore()
                store[UPDATES_KEY] = { attempted_at = os.time(), checked_at = os.time(),
                    result = { count = 0, checked = 2, failed = 0, plugins = {} } }
                assert.are.equal(CHECK_ITEM .. " (last: 0 pending)", check_item(items).text_func())
                check_item(items).callback()
                assert.is_not_nil(shown[1].text:find("Checking in the background", 1, true))
                check_item(items).callback()
                assert.are.equal("A check is already running.", shown[2].text)
                run_scheduled(); run_scheduled()
                assert.are.equal(1, store[UPDATES_KEY].result.count)
                assert.are.equal(CHECK_ITEM .. " (last: 1 pending)", check_item(items).text_func())
            end)
        end)
    end)

    it("going to sleep stops a running check, and the old result stays", function()
        local ffiutil = Fakes.ffiutil({ child_hangs = true })
        with_child_modules(ffiutil, function()
            run({ true, {} }, function(plugin)
                plugin.ui.appstore = appstore()
                store[UPDATES_KEY] = { attempted_at = 5, checked_at = 6,
                    result = { count = 4, checked = 4, failed = 0, plugins = {} } }
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
                plugin:onSuspend()
                assert.is_true(ffiutil.killed)
                run_scheduled()
                assert.is_nil(HATelemetry._updates_check)
                assert.are.equal(4, store[UPDATES_KEY].result.count)
            end)
        end)
    end)

    local function alpha_and_beta()
        local list = {
            { dirname = "alpha.koplugin", name = "Alpha", version = "1.0", owner = "someone", repo = "alpha" },
            { dirname = "beta.koplugin", name = "Beta", version = "2.3", owner = "someone", repo = "beta" },
        }
        return list, Fakes.appstore(list, {
            ["alpha.koplugin"] = { release = "v1.1", version = "1.1", ts = 1700000000 },
            ["beta.koplugin"] = { release = "v2.3", version = "2.3", ts = 1700000000 },
        })
    end

    it("while an update is pending, a check-in looks again without network and reports an installed update at once", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin, _, posts)
                local list, store_app = alpha_and_beta()
                plugin.ui.appstore = store_app
                assert.is_true(plugin:push(true)) -- the online check is due
                run_scheduled()
                assert.are.equal(1, posts[2].plugin_updates)
                assert.are.equal(2, #store_app.lookups)
                -- as if the online check was a while ago: a look must leave both times alone
                local attempted, checked_at = os.time() - 100, os.time() - 90
                store[UPDATES_KEY].attempted_at, store[UPDATES_KEY].checked_at = attempted, checked_at

                list[1].version = "1.1" -- Alpha's update gets installed, KOReader restarts
                HATelemetry._rechecked_at = nil
                assert.is_true(plugin:push(true))
                assert.are.equal(1, posts[3].plugin_updates) -- not known yet
                assert.is_not_nil(HATelemetry._updates_check)
                run_scheduled()
                assert.are.equal(2, #store_app.lookups) -- GitHub was not asked
                assert.are.equal(4, #posts)
                assert.are.equal(0, posts[4].plugin_updates)
                assert.is_nil(posts[4].plugin_update_list)
                assert.are.equal(2, posts[4].plugin_updates_checked) -- still the online check's
                assert.are.equal(attempted, store[UPDATES_KEY].attempted_at)
                assert.are.equal(checked_at, store[UPDATES_KEY].checked_at)

                HATelemetry._rechecked_at = nil -- nothing pending: nothing to look for
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
            end)
        end)
    end)

    it("a look that finds nothing new sends nothing, and the next one waits", function()
        local PluginUpdates = require("plugin_updates")
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin, _, posts)
                local _, store_app = alpha_and_beta()
                plugin.ui.appstore = store_app
                assert.is_true(plugin:push(true))
                run_scheduled()
                assert.are.equal(2, #posts)

                HATelemetry._rechecked_at = nil -- KOReader restarted, nothing was installed
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
                local lines = #logged
                run_scheduled()
                assert.are.equal(3, #posts)
                assert.are.equal(lines, #logged) -- nothing saved, nothing logged
                assert.are.equal(1, store[UPDATES_KEY].result.count)

                assert.is_true(plugin:push(true)) -- a moment later: no look
                assert.is_nil(HATelemetry._updates_check)
                HATelemetry._rechecked_at = os.time() - PluginUpdates.RECHECK_EVERY
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
                assert.are.equal(2, #store_app.lookups)
            end)
        end)
    end)

    it("a result saved by a version that kept no answers gets no look without network", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin)
                local _, store_app = alpha_and_beta()
                plugin.ui.appstore = store_app
                store[UPDATES_KEY] = { attempted_at = os.time(), checked_at = os.time(),
                    result = { count = 1, checked = 2, failed = 0, plugins = { { name = "Alpha" } } } }
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
            end)
        end)
    end)

    it("Home Assistant's check_plugin_updates command starts the online check, though none is due", function()
        with_child_modules(Fakes.ffiutil(), function()
            local reply = { true, { { type = "check_plugin_updates" } } }
            run(reply, function(plugin, _, posts)
                local _, store_app = alpha_and_beta()
                plugin.ui.appstore = store_app
                local at = os.time() - 3600
                store[UPDATES_KEY] = { attempted_at = at, checked_at = at + 30,
                    result = { count = 0, checked = 2, failed = 0, plugins = {} } }
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
                reply[2] = {} -- Home Assistant hands a command over once
                run_scheduled()
                assert.are.equal(2, #store_app.lookups) -- GitHub was asked
                assert.are.equal(2, #posts)
                assert.are.equal(1, posts[2].plugin_updates)
                assert.is_true(store[UPDATES_KEY].attempted_at > at)

                -- Asked again with one pending and the look without network due: still
                -- the online check, and its result is sent though nothing changed.
                HATelemetry._rechecked_at = nil
                reply[2] = { { type = "check_plugin_updates" } }
                assert.is_true(plugin:push(true))
                reply[2] = {}
                run_scheduled()
                assert.are.equal(4, #store_app.lookups)
                assert.are.equal(4, #posts)
                assert.are.equal(1, posts[4].plugin_updates)
            end)
        end)
    end)

    it("the command without AppStore is logged and the check-in still succeeds", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, { { type = "check_plugin_updates" } } }, function(plugin)
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
                assert.is_not_nil(logged[#logged]:find("The AppStore plugin is not installed.", 1, true))
            end)
        end)
    end)

    local DAYS_ITEM = "Plugin update check every (days)"
    local function days_item(items)
        for _, entry in ipairs(items) do
            if entry.text_func and entry.text_func():find(DAYS_ITEM, 1, true) then return entry end
        end
    end
    local function checked_days_ago(days)
        local at = os.time() - days * 24 * 3600
        return { attempted_at = at, checked_at = at + 30,
            result = { count = 0, checked = 2, failed = 0, plugins = {} } }
    end

    it("checks online every 3 days unless the menu says otherwise", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin, items)
                plugin.ui.appstore = appstore()
                assert.are.equal(3, plugin.settings.updates_check_days)
                assert.are.equal(DAYS_ITEM .. ": 3", days_item(items).text_func())
                store[UPDATES_KEY] = checked_days_ago(2)
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
                store[UPDATES_KEY] = checked_days_ago(4)
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
            end)
            run({ true, {} }, function(plugin)
                plugin.ui.appstore = appstore()
                plugin.settings.updates_check_days = 5
                store[UPDATES_KEY] = checked_days_ago(4)
                assert.is_true(plugin:push(true))
                assert.is_nil(HATelemetry._updates_check)
            end)
        end)
    end)

    it("the menu sets the days between online checks, 1 to 30, and saves them", function()
        run({ true, {} }, function(plugin, items)
            plugin.ui.appstore = appstore()
            local updated = 0
            local function set(text)
                typed = text
                days_item(items).callback({ updateItems = function() updated = updated + 1 end })
                shown[#shown].buttons[1][2].callback()
            end
            set("5")
            assert.are.equal(5, plugin.settings.updates_check_days)
            assert.are.equal(5, store["hatelemetry"].updates_check_days)
            assert.are.equal(DAYS_ITEM .. ": 5", days_item(items).text_func())
            assert.are.equal("5", (function() typed = "x"; days_item(items).callback({}); return shown[#shown].input end)())
            set("1.9")
            assert.are.equal(1, plugin.settings.updates_check_days)
            for _, bad in ipairs({ "0", "31", "-2", "soon", "" }) do
                set(bad)
                assert.are.equal(1, plugin.settings.updates_check_days)
            end
            assert.are.equal(2, updated)
            plugin.ui.appstore = nil
            assert.is_false(days_item(items).enabled_func())
        end)
    end)

    it("a damaged saved value counts as 3 days and does not break the menu", function()
        with_child_modules(Fakes.ffiutil(), function()
            run({ true, {} }, function(plugin, items)
                plugin.ui.appstore = appstore()
                for _, bad in ipairs({ "soon", 0, 400, false }) do
                    plugin.settings.updates_check_days = bad
                    assert.are.equal(DAYS_ITEM .. ": 3", days_item(items).text_func())
                end
                plugin.settings.updates_check_days = "soon"
                store[UPDATES_KEY] = checked_days_ago(4)
                assert.is_true(plugin:push(true))
                assert.is_not_nil(HATelemetry._updates_check)
            end)
        end)
    end)

    -- Runs fn with the plugin's settings as KOReader would have saved them.
    local function with_saved(settings, fn)
        local kept = {}
        for k, v in pairs(saved_settings) do kept[k] = v; saved_settings[k] = nil end
        for k, v in pairs(settings) do saved_settings[k] = v end
        local ok, err = pcall(run, { true, {} }, fn)
        for k in pairs(saved_settings) do saved_settings[k] = nil end
        for k, v in pairs(kept) do saved_settings[k] = v end
        if not ok then error(err, 0) end
    end

    it("a reader with nothing saved checks in on events and on the timed loop", function()
        with_saved({}, function(plugin)
            assert.is_true(plugin.settings.enabled)
            assert.is_true(plugin.settings.loop_enabled)
        end)
    end)

    it("a reader that switched check-ins or the timed loop off keeps them off", function()
        with_saved({ enabled = false, loop_enabled = false }, function(plugin)
            assert.is_false(plugin.settings.enabled)
            assert.is_false(plugin.settings.loop_enabled)
        end)
        with_saved({ enabled = true, loop_enabled = false }, function(plugin)
            assert.is_true(plugin.settings.enabled)
            assert.is_false(plugin.settings.loop_enabled)
        end)
    end)

    it("a new reader whose ha_config.lua is not filled in starts, sends nothing and keeps its loop", function()
        cfg.webhook_id = "ColeSeuWebhookIdAqui"
        local ok, err = pcall(with_saved, {}, function(plugin, _, posts)
            HATelemetry._initialized = nil -- a real start: init() checks in and starts the loop
            assert.has_no.errors(function() plugin:init() end)
            assert.are.equal(0, #posts)
            assert.are.equal(1, #scheduled)
            assert.has_no.errors(scheduled[1].fn)
            assert.are.equal(0, #posts)
            assert.are.equal(2, #scheduled)
        end)
        cfg.webhook_id = "abc123"
        if not ok then error(err, 0) end
    end)

    it("the timed check-in goes through the plugin object alive now, not the one that started it", function()
        run({ true, {} }, function(plugin)
            plugin.settings.loop_enabled = true
            plugin:pushLoop(true)
            assert.are.equal(1, #scheduled)
            -- A book was opened: KOReader made a new plugin object, which sees it.
            local checked_in
            local newer = setmetatable({ settings = plugin.settings,
                push = function(me) checked_in = me end }, HATelemetry)
            HATelemetry._current = newer
            scheduled[1].fn()
            assert.are.equal(newer, checked_in)
            assert.are.equal(2, #scheduled)
            plugin.settings.loop_enabled = nil
        end)
    end)

    it("says the result again shortly after a command Home Assistant shows as state, once", function()
        local reply = { true, { { type = "set_frontlight_power", value = true },
            { type = "sync_now" }, { type = "set_warmth", value = 3 } } }
        run(reply, function(plugin, _, posts)
            plugin:push(true)
            assert.are.equal(1, #scheduled)
            assert.are.equal(HATelemetry.confirm, scheduled[1].task)
            assert.are.equal(0.5, scheduled[1].seconds)
            reply[2] = {}
            scheduled[1].fn()
            assert.are.equal(2, #posts)
            assert.are.equal(1, #scheduled)
        end)
    end)

    it("says nothing again after commands that show no state, on the way to sleep, or asleep", function()
        for _, cmd in ipairs({ { type = "page_turn", value = 1 }, { type = "show_message", text = "x" },
            { type = "set_wifi", value = true }, { type = "suspend" }, { type = "refresh" } }) do
            run({ true, { cmd } }, function(plugin)
                plugin:push(true)
                assert.are.equal(0, #scheduled)
            end)
        end
        local reply = { true, { { type = "set_warmth", value = 3 } } }
        run(reply, function(plugin, _, posts)
            plugin:push(false)
            assert.are.equal(0, #scheduled)
            plugin:push(true)
            assert.are.equal(1, #scheduled)
            HATelemetry._asleep = true
            scheduled[1].fn()
            assert.are.equal(2, #posts)
            HATelemetry._asleep = false
            plugin:push(true)
            plugin:onSuspend()
            assert.are.equal(0, #scheduled)
        end)
    end)

    it("stops saying it again once the budget for ring check-ins is used up", function()
        run({ true, { { type = "set_warmth", value = 3 } } }, function(plugin)
            HATelemetry._ring_times = {}
            for _ = 1, require("rt_proto").BURST do
                table.insert(HATelemetry._ring_times, os.time())
            end
            plugin:push(true)
            assert.are.equal(0, #scheduled)
        end)
    end)

    describe("realtime link", function()
        local Realtime = require("realtime")
        local OFFER = { heartbeat = 50, wait = 50 }
        local calls

        -- Runs fn with the link's process side replaced by a recorder.
        local function with_link(supported, fn)
            calls = {}
            local real = { Realtime.supported, Realtime.hold, Realtime.stop }
            Realtime.supported = function() return supported end
            Realtime.hold = function(heartbeat, dir)
                calls[#calls + 1] = "hold " .. heartbeat .. " " .. dir
                return true
            end
            Realtime.stop = function() calls[#calls + 1] = "stop" end
            local ok, err = pcall(fn)
            Realtime.supported, Realtime.hold, Realtime.stop = real[1], real[2], real[3]
            if not ok then error(err, 0) end
        end

        it("holds the link when a check-in's reply offers it", function()
            with_link(true, function()
                run({ true, {}, nil, nil, OFFER }, function(plugin)
                    assert.is_true(plugin:push(true))
                    assert.are.same({ "hold 50 plugins/hatelemetry.koplugin" }, calls)
                end)
            end)
        end)

        it("drops it when the reply doesn't, or the reader can't run the helper", function()
            with_link(true, function()
                run({ true, {} }, function(plugin)
                    assert.is_true(plugin:push(true))
                    assert.are.same({ "stop" }, calls)
                end)
            end)
            with_link(false, function()
                run({ true, {}, nil, nil, OFFER }, function(plugin)
                    assert.is_true(plugin:push(true))
                    assert.are.same({ "stop" }, calls)
                end)
            end)
        end)

        it("takes a heartbeat from the reply only within bounds", function()
            with_link(true, function()
                run({ true, {}, nil, nil, { heartbeat = "0; rm -rf /" } }, function(plugin)
                    plugin:push(true)
                    assert.are.same({ "hold 50 plugins/hatelemetry.koplugin" }, calls)
                end)
            end)
        end)

        it("passes the long poll's wait on, within bounds", function()
            with_link(true, function()
                local waits = {}
                Realtime.hold = function(_, _, _, _, wait) waits[#waits + 1] = wait return true end
                run({ true, {}, nil, nil, { heartbeat = 50, wait = 120 } }, function(plugin)
                    plugin:push(true)
                end)
                run({ true, {}, nil, nil, { heartbeat = 50, wait = "all day" } }, function(plugin)
                    plugin:push(true)
                end)
                assert.are.same({ 120, 50 }, waits)
            end)
        end)

        it("says with every check-in how the link is held", function()
            local real = Realtime.transport
            local ok, err = pcall(function()
                run({ true, {} }, function(plugin, _, posts)
                    plugin:push(true)
                    assert.are.equal("off", posts[1].realtime) -- no helper runs here
                    Realtime.transport = function() return "long_poll" end
                    plugin:push(true)
                    assert.are.equal("long_poll", posts[2].realtime)
                    Realtime.transport = function() error("no such file") end
                    assert.is_true(plugin:push(true))
                    assert.is_nil(posts[3].realtime)
                end)
            end)
            Realtime.transport = real
            if not ok then error(err, 0) end
        end)

        it("counts a page turned from Home Assistant as somebody reading, nothing else", function()
            run({ true, {} }, function(plugin)
                local hooks, events = {}, {}
                UIManager.event_hook = { execute = function(_, name) hooks[#hooks + 1] = name end }
                plugin.ui.handleEvent = function(_, ev) events[#events + 1] = ev.name end
                local Commands = require("commands")
                local ok, err = pcall(function()
                    -- In the library there is no page to turn.
                    Commands.apply({ type = "page_turn", value = 1 }, plugin:commandDeps())
                    assert.are.same({}, hooks)
                    plugin.ui.document = {}
                    Commands.apply({ type = "page_turn", value = 1 }, plugin:commandDeps())
                    assert.are.same({ "InputEvent" }, hooks)
                    assert.are.same({ "GotoViewRel", "GotoViewRel" }, events)
                    Commands.apply({ type = "refresh" }, plugin:commandDeps())
                    Commands.apply({ type = "set_frontlight", value = 5 }, plugin:commandDeps())
                    Commands.apply({ type = "goto_chapter", value = 1 }, plugin:commandDeps())
                    assert.are.same({ "InputEvent" }, hooks)
                    -- A KOReader without the hook still turns the page.
                    UIManager.event_hook = nil
                    Commands.apply({ type = "page_turn", value = -1 }, plugin:commandDeps())
                    assert.are.equal(3, #events)
                end)
                UIManager.event_hook = nil
                if not ok then error(err, 0) end
            end)
        end)

        it("stops for sleep before the last check-in, whose offer starts nothing", function()
            with_link(true, function()
                run({ true, {}, nil, nil, OFFER }, function(plugin, _, posts)
                    plugin:onSuspend()
                    assert.are.equal(1, #posts)
                    assert.are.same({ "stop" }, calls)
                    plugin:onResume()
                    plugin:push(true)
                    assert.are.equal("hold 50 plugins/hatelemetry.koplugin", calls[#calls])
                end)
            end)
        end)

        it("stops when telemetry is switched off or the network goes", function()
            with_link(true, function()
                run({ true, {}, nil, nil, OFFER }, function(plugin, items)
                    item(items, "Send telemetry on sleep/wake & open/close").callback()
                    assert.is_false(plugin.settings.enabled)
                    assert.are.same({ "stop" }, calls)
                    plugin.settings.enabled = true
                    plugin:onNetworkDisconnected()
                    assert.are.same({ "stop", "stop" }, calls)
                end)
            end)
        end)

        it("a link that fails does not fail the check-in", function()
            with_link(true, function()
                Realtime.hold = function() error("no pipe today") end
                run({ true, {}, nil, nil, OFFER }, function(plugin)
                    assert.is_true(plugin:push(true))
                    assert.is_not_nil(logged[#logged]:find("no pipe today", 1, true))
                end)
                Realtime.hold = function() return false, "/tmp/x is not a pipe" end
                run({ true, {}, nil, nil, OFFER }, function(plugin)
                    assert.is_true(plugin:push(true))
                    assert.is_not_nil(logged[#logged]:find("is not a pipe", 1, true))
                end)
            end)
        end)

        it("checks in at once on a ring, once for rings that come together", function()
            with_link(true, function()
                run({ true, {} }, function(_, _, posts)
                    HATelemetry.onRing()
                    HATelemetry.onRing()
                    assert.are.equal(1, #scheduled)
                    assert.are.equal(0, scheduled[1].seconds)
                    scheduled[1].fn()
                    assert.are.equal(1, #posts)
                    assert.is_true(posts[1].reading ~= false)
                end)
            end)
        end)

        it("delays a ring that follows a ring's check-in closely, and still runs it", function()
            with_link(true, function()
                run({ true, {} }, function(_, _, posts)
                    HATelemetry.onRing()
                    scheduled[1].fn()
                    HATelemetry.onRing()
                    assert.are.equal(2, #scheduled)
                    assert.is_true(scheduled[2].seconds > 0 and scheduled[2].seconds <= 2)
                    scheduled[2].fn()
                    assert.are.equal(2, #posts)
                end)
            end)
        end)

        it("ignores a ring while asleep or switched off", function()
            with_link(true, function()
                run({ true, {} }, function(plugin, _, posts)
                    HATelemetry._asleep = true
                    HATelemetry.onRing()
                    HATelemetry._asleep = false
                    plugin.settings.enabled = false
                    HATelemetry.onRing()
                    assert.are.equal(0, #scheduled)
                    -- One that was waiting when the reader went to sleep does nothing.
                    plugin.settings.enabled = true
                    HATelemetry.onRing()
                    HATelemetry._asleep = true
                    scheduled[1].fn()
                    assert.are.equal(0, #posts)
                    HATelemetry._asleep = false
                    HATelemetry.onRing()
                    assert.are.equal(2, #scheduled)
                end)
            end)
        end)

        it("after a wake, looks again every 3 seconds while there is no network", function()
            with_link(true, function()
                run({ false, {}, "Network is unreachable", "connection" }, function(plugin, _, posts)
                    plugin:onResume()
                    assert.are.equal(8, scheduled[1].seconds)
                    scheduled[1].fn()
                    assert.are.equal(1, #posts)
                    assert.are.equal(3, scheduled[2].seconds)
                    connected = false -- KOReader itself says so: nothing is sent
                    scheduled[2].fn()
                    connected = true
                    assert.are.equal(1, #posts)
                    assert.are.equal(3, scheduled[3].seconds)
                    -- Asleep again before the next look: it does nothing.
                    HATelemetry._asleep = true
                    scheduled[3].fn()
                    assert.are.equal(3, #scheduled)
                end)
            end)
        end)

        it("after a wake, stops looking once a check-in works, fails otherwise, or 20 looks pass", function()
            with_link(true, function()
                run({ true, {} }, function(plugin, _, posts)
                    plugin:onResume()
                    scheduled[1].fn()
                    assert.are.equal(1, #posts)
                    assert.are.equal(1, #scheduled)
                end)
                -- Home Assistant not answering costs seconds each time: once only.
                run({ false, {}, "timeout", "connection" }, function(plugin)
                    plugin:onResume()
                    scheduled[1].fn()
                    assert.are.equal(1, #scheduled)
                end)
                run({ false, {}, "Network is unreachable", "connection" }, function(plugin, _, posts)
                    plugin:onResume()
                    for look = 1, 30 do
                        if scheduled[look] then scheduled[look].fn() end
                    end
                    assert.are.equal(21, #posts)
                end)
            end)
        end)

        it("checks in when the network comes up, unless one just went through", function()
            with_link(true, function()
                run({ true, {} }, function(plugin)
                    plugin:onNetworkConnected()
                    assert.are.equal(1, #scheduled)
                    assert.are.equal(1, scheduled[1].seconds)
                    assert.are.equal(HATelemetry.pushAfterWake, scheduled[1].task)
                    HATelemetry._asleep = true
                    plugin:onNetworkConnected()
                    HATelemetry._asleep = false
                    assert.is_true(plugin:push(true))
                    local before = #scheduled
                    plugin:onNetworkConnected()
                    assert.are.equal(before, #scheduled)
                end)
            end)
        end)
    end)

    it("never puts the webhook id on screen or in the log", function()
        cfg.webhook_id = "SECRET-ID"
        local ok, err = pcall(run, { false, {}, "timeout", "connection" }, function(_, items)
            item(items, "Test connection").callback()
            for _, widget in ipairs(shown) do
                assert.is_nil(widget.text:find("SECRET-ID", 1, true))
            end
            for _, line in ipairs(logged) do
                assert.is_nil(line:find("SECRET-ID", 1, true))
            end
        end)
        cfg.webhook_id = "abc123"
        if not ok then error(err, 0) end
    end)
end)
