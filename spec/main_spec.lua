-- Loads main.lua with stand-ins for KOReader's modules and drives "Test connection".
-- Nothing else covers main.lua, and a main.lua that fails to load on a reader can't
-- be undone from Home Assistant.

describe("main.lua", function()
    local shown, dirty, logged = {}, 0, {}
    local connected = true
    local cfg = { host = "ha.example.com", port = 443, https = true, webhook_id = "abc123",
        token = "left over from REST mode" }
    local saved_settings = { entity_prefix = "old_rest_prefix", enabled = true, interval = 120 }

    local UIManager = {
        show = function(_, widget) shown[#shown + 1] = widget end,
        close = function() end,
        scheduleIn = function() end,
        unschedule = function() end,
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
        ["ui/widget/inputdialog"] = { new = function(_, o) return o end },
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
        shown, dirty, logged = {}, 0, {}
        local posts = {}
        local real_post, real_settings = HAWebhook.post, rawget(_G, "G_reader_settings")
        HAWebhook.post = function(_, snapshot)
            posts[#posts + 1] = snapshot
            return reply[1], reply[2], reply[3], reply[4]
        end
        _G.G_reader_settings = {
            readSetting = function() return saved_settings end,
            saveSetting = function() end,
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
