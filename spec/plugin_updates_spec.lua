local PluginUpdates = require("plugin_updates")
local Fakes = require("spec.plugin_updates_fakes")

-- Invented plugins: one with a newer release, one up to date, one never matched with
-- a repository, one whose repository has no releases and a newer version in its files.
local function installed()
    return {
        { dirname = "alpha.koplugin", name = "Alpha", version = "1.0", owner = "someone", repo = "alpha" },
        { dirname = "beta.koplugin", name = "Beta", version = "2.3", owner = "someone", repo = "beta" },
        { dirname = "byhand.koplugin", name = "Copied by hand", version = "0.1" },
        { dirname = "gamma.koplugin", name = "Gamma", version = "0.9", owner = "other", repo = "gamma" },
    }
end
local function remote()
    return {
        ["alpha.koplugin"] = { release = "v1.1", version = "1.1", ts = 1700000000 },
        ["beta.koplugin"] = { release = "v2.3", version = "2.3", ts = 1700000000 },
        ["gamma.koplugin"] = { version = "1.0", ts = 1700000500 },
    }
end

describe("PluginUpdates.check", function()
    it("counts and names the plugins AppStore says have an update", function()
        local appstore = Fakes.appstore(installed(), remote())
        local result = PluginUpdates.check(appstore, 1800000000)
        assert.are.equal(2, result.count)
        assert.are.equal(3, result.checked)
        assert.are.equal(0, result.failed)
        assert.are.equal(2, #result.plugins)
        assert.are.equal("Alpha", result.plugins[1].name)
        assert.are.equal("1.0", result.plugins[1].installed)
        assert.are.equal("v1.1", result.plugins[1].available)
        assert.are.equal("Gamma", result.plugins[2].name)
        assert.are.equal("1.0", result.plugins[2].available)
        -- a plugin not matched with a repository is not looked up
        assert.are.equal(3, #appstore.lookups)
    end)

    it("does not let the lookup write AppStore's install records", function()
        local appstore = Fakes.appstore(installed(), remote())
        PluginUpdates.check(appstore, 1800000000)
        assert.are.equal(0, appstore.record_writes)
    end)

    it("forgets what AppStore knew before, so a release that is gone is not reported", function()
        local answers = remote()
        answers["alpha.koplugin"] = { version = "1.0", ts = 1700000000 }
        local appstore = Fakes.appstore(installed(), answers)
        appstore.updates_state = { remote_info = {
            ["alpha.koplugin"] = { release_tag_name = "v9.9", release_published_at = 1 },
        } }
        local result = PluginUpdates.check(appstore, 1800000000)
        assert.are.equal(1, result.count)
        assert.are.equal("Gamma", result.plugins[1].name)
    end)

    it("counts a lookup with no date as failed: GitHub's API did not answer", function()
        -- A rate-limited lookup still returns the version it read from the repository's
        -- files, with a zero date and no error.
        local answers = remote()
        answers["alpha.koplugin"] = { version = "1.0", ts = 0 }
        local result = PluginUpdates.check(Fakes.appstore(installed(), answers), 1800000000)
        assert.are.equal(1, result.failed)
        assert.are.equal(3, result.checked)
        assert.are.equal(1, result.count)
    end)

    it("counts a lookup that reports an error as failed", function()
        local answers = remote()
        answers["beta.koplugin"] = { ts = 0, err = "HTTP 403" }
        local result = PluginUpdates.check(Fakes.appstore(installed(), answers), 1800000000)
        assert.are.equal(1, result.failed)
        assert.are.equal(2, result.count)
    end)

    it("gives no result when no lookup got an answer", function()
        local answers = {
            ["alpha.koplugin"] = { ts = 0, err = "HTTP 403" },
            ["beta.koplugin"] = { version = "2.3", ts = 0 },
            ["gamma.koplugin"] = { err = "timeout" },
        }
        local result, reason = PluginUpdates.check(Fakes.appstore(installed(), answers), 1800000000)
        assert.is_nil(result)
        assert.are.equal("no answer from GitHub for any plugin", reason)
    end)

    it("reports zero when nothing is matched with a repository", function()
        local appstore = Fakes.appstore({ { dirname = "byhand.koplugin", name = "By hand", version = "1" } }, {})
        local result = PluginUpdates.check(appstore, 1800000000)
        assert.are.equal(0, result.count)
        assert.are.equal(0, result.checked)
        assert.are.equal(0, #result.plugins)
    end)

    it("gives no result, and no error, for an AppStore without these methods", function()
        local result, reason
        assert.has_no.errors(function()
            result, reason = PluginUpdates.check({ collectUpdateSummary = function() end }, 1)
        end)
        assert.is_nil(result)
        assert.is_not_nil(reason)
        assert.is_nil((PluginUpdates.check(nil, 1)))
    end)
end)

describe("PluginUpdates.sanitize", function()
    it("keeps a result's numbers and names", function()
        local out = PluginUpdates.sanitize({ count = 2, checked = 5, failed = 1, plugins = {
            { name = "Alpha", installed = "1.0", available = "v1.1" }, { name = "Gamma" } } })
        assert.are.equal(2, out.count)
        assert.are.equal(5, out.checked)
        assert.are.equal(1, out.failed)
        assert.are.equal("v1.1", out.plugins[1].available)
        assert.is_nil(out.plugins[2].installed)
    end)

    it("turns what is not a result into nil", function()
        assert.is_nil(PluginUpdates.sanitize(nil))
        assert.is_nil(PluginUpdates.sanitize("2"))
        assert.is_nil(PluginUpdates.sanitize({ plugins = {} }))
        assert.is_nil(PluginUpdates.sanitize({ count = -1 }))
        assert.is_nil(PluginUpdates.sanitize({ count = 0 / 0 }))
    end)

    it("accepts a result with no list, and versions that are numbers", function()
        local out = PluginUpdates.sanitize({ count = 1.0, plugins = { { name = "Alpha", installed = 1.5 } } })
        assert.are.equal(1, out.count)
        assert.are.equal(0, out.checked)
        assert.are.equal("1.5", out.plugins[1].installed)
        assert.are.equal(0, #PluginUpdates.sanitize({ count = 0 }).plugins)
    end)

    it("lists at most MAX_LISTED plugins and skips entries without a name", function()
        local plugins = { { installed = "1" }, "nonsense" }
        for i = 1, 30 do plugins[#plugins + 1] = { name = "Plugin " .. i } end
        local out = PluginUpdates.sanitize({ count = 30, plugins = plugins })
        assert.are.equal(PluginUpdates.MAX_LISTED, #out.plugins)
        assert.are.equal("Plugin 1", out.plugins[1].name)
        assert.are.equal(30, out.count)
    end)

    it("cuts long text without splitting a UTF-8 character, and drops control characters", function()
        local long = string.rep("a", PluginUpdates.MAX_TEXT - 1) .. "é" .. "tail" -- é is 2 bytes
        local out = PluginUpdates.sanitize({ count = 1, plugins = {
            { name = long, installed = "1\n2\t3", available = string.rep("日", 40) } } })
        assert.are.equal(string.rep("a", PluginUpdates.MAX_TEXT - 1), out.plugins[1].name)
        assert.are.equal("1 2 3", out.plugins[1].installed)
        assert.are.equal(string.rep("日", 20), out.plugins[1].available) -- 3 bytes each
    end)
end)

describe("PluginUpdates.run", function()
    local function deps(ffiutil, appstore)
        local sched = Fakes.scheduler()
        return {
            appstore = appstore or Fakes.appstore(installed(), remote()),
            ffiutil = ffiutil,
            json = Fakes.json(),
            schedule = sched.schedule,
            now = function() return 1800000000 end,
        }, sched
    end

    -- The child stops every settings file from being written; here it runs in-process.
    local function with_settings_module(fn)
        local before = package.loaded["luasettings"]
        local flushed = 0
        local LuaSettings = { flush = function() flushed = flushed + 1 end }
        package.loaded["luasettings"] = LuaSettings
        local ok, err = pcall(fn, LuaSettings, function() return flushed end)
        package.loaded["luasettings"] = before
        if not ok then error(err, 0) end
    end

    it("hands back the result once the child has finished, and closes the pipe", function()
        with_settings_module(function()
            local ffiutil = Fakes.ffiutil({ polls_until_done = 2 })
            local d, sched = deps(ffiutil)
            local got, calls = nil, 0
            local handle = PluginUpdates.run(d, function(result) got = result; calls = calls + 1 end)
            assert.is_not_nil(handle)
            assert.are.equal(PluginUpdates.POLL, sched.tasks[1].seconds)
            sched.run(); sched.run()
            assert.is_nil(got)
            sched.run()
            assert.are.equal(1, calls)
            assert.are.equal(2, got.count)
            assert.are.equal("Alpha", got.plugins[1].name)
            assert.is_true(ffiutil.closed)
            assert.are.equal(0, #sched.tasks)
        end)
    end)

    it("stops settings files being written in the child", function()
        with_settings_module(function(LuaSettings, flushed)
            PluginUpdates.run((deps(Fakes.ffiutil())), function() end)
            LuaSettings.flush()
            assert.are.equal(0, flushed())
        end)
    end)

    it("reports the reason when the check gives no result", function()
        with_settings_module(function()
            local d, sched = deps(Fakes.ffiutil(), {})
            local got, reason = "unset", nil
            PluginUpdates.run(d, function(result, why) got, reason = result, why end)
            sched.run()
            assert.is_nil(got)
            assert.are.equal("the AppStore plugin has no update check this plugin knows", reason)
        end)
    end)

    it("reports an error thrown inside AppStore as a reason", function()
        with_settings_module(function()
            local broken = Fakes.appstore(installed(), remote())
            broken.fetchRemoteVersionForRecord = function() error("renamed upstream") end
            local d, sched = deps(Fakes.ffiutil(), broken)
            local got, reason = "unset", nil
            PluginUpdates.run(d, function(result, why) got, reason = result, why end)
            sched.run()
            assert.is_nil(got)
            assert.is_not_nil(reason:find("renamed upstream", 1, true))
        end)
    end)

    it("says so when the child cannot be started", function()
        local d, sched = deps(Fakes.ffiutil({ fork_fails = true }))
        local handle, reason = PluginUpdates.run(d, function() error("must not be called") end)
        assert.is_nil(handle)
        assert.are.equal("fork failed: no memory", reason)
        assert.are.equal(0, #sched.tasks)
    end)

    it("kills a child that takes too long, collects it and reports it", function()
        local ffiutil = Fakes.ffiutil({ child_hangs = true })
        local d, sched = deps(ffiutil)
        local got, reason, calls = "unset", nil, 0
        PluginUpdates.run(d, function(result, why) got, reason, calls = result, why, calls + 1 end)
        for _ = 1, PluginUpdates.TIMEOUT / PluginUpdates.POLL - 1 do sched.run() end
        assert.is_false(ffiutil.killed)
        sched.run()
        assert.is_true(ffiutil.killed)
        assert.are.equal(0, calls)
        sched.run()
        assert.are.equal(1, calls)
        assert.is_nil(got)
        assert.are.equal("timed out", reason)
        assert.is_true(ffiutil.closed)
        assert.are.equal(0, #sched.tasks)
    end)

    it("stop() kills a running check, once", function()
        local ffiutil = Fakes.ffiutil({ child_hangs = true })
        local d, sched = deps(ffiutil)
        local reason
        local handle = PluginUpdates.run(d, function(_, why) reason = why end)
        PluginUpdates.stop(d, handle, "the reader went to sleep")
        PluginUpdates.stop(d, handle, "again")
        assert.is_true(ffiutil.killed)
        sched.run()
        assert.are.equal("the reader went to sleep", reason)
    end)
end)

describe("PluginUpdates.due", function()
    local day = 24 * 3600
    local now = 1800000000
    local good = { count = 0, checked = 3, failed = 0, plugins = {} }

    it("is due when never tried, or when the clock went backwards", function()
        assert.is_true(PluginUpdates.due(nil, now))
        assert.is_true(PluginUpdates.due({}, now))
        assert.is_true(PluginUpdates.due({ attempted_at = now + 60 }, now))
    end)

    it("waits three days after a complete check, or the time it is given", function()
        local function checked(days_ago)
            return { attempted_at = now - days_ago * day, checked_at = now - days_ago * day + 30, result = good }
        end
        assert.is_false(PluginUpdates.due(checked(2), now))
        assert.is_true(PluginUpdates.due(checked(3), now))
        assert.is_false(PluginUpdates.due(checked(6), now, 7 * day))
        assert.is_true(PluginUpdates.due(checked(7), now, 7 * day))
        assert.is_true(PluginUpdates.due(checked(1), now, day))
    end)

    it("still tries again after a day, whatever the time between complete checks", function()
        assert.is_false(PluginUpdates.due({ attempted_at = now - 3600 }, now, 7 * day))
        assert.is_true(PluginUpdates.due({ attempted_at = now - day }, now, 7 * day))
    end)

    it("tries again after a day when the last try gave no result", function()
        local saved = { attempted_at = now - 3600, checked_at = now - 8 * day, result = good }
        assert.is_false(PluginUpdates.due(saved, now))
        saved.attempted_at = now - day
        assert.is_true(PluginUpdates.due(saved, now))
        assert.is_false(PluginUpdates.due({ attempted_at = now - 3600 }, now))
        assert.is_true(PluginUpdates.due({ attempted_at = now - day }, now))
    end)

    it("tries again after a day when some lookups failed", function()
        local partial = { count = 1, checked = 3, failed = 1, plugins = {} }
        local saved = { attempted_at = now - day, checked_at = now - day + 30, result = partial }
        assert.is_true(PluginUpdates.due(saved, now))
        saved = { attempted_at = now - day + 60, checked_at = now - day + 90, result = partial }
        assert.is_false(PluginUpdates.due(saved, now))
    end)
end)

describe("PluginUpdates.add_to_snapshot", function()
    it("adds the saved result to a check-in", function()
        local snapshot = { battery_level = 80 }
        PluginUpdates.add_to_snapshot(snapshot, { checked_at = 1800000000, result = {
            count = 1, checked = 4, failed = 0,
            plugins = { { name = "Alpha", installed = "1.0", available = "v1.1" } } } })
        assert.are.equal(1, snapshot.plugin_updates)
        assert.are.equal(4, snapshot.plugin_updates_checked)
        assert.are.equal(0, snapshot.plugin_updates_failed)
        assert.are.equal("2027-01-15T08:00:00Z", snapshot.plugin_updates_at)
        assert.are.equal("Alpha", snapshot.plugin_update_list[1].name)
        assert.are.equal(80, snapshot.battery_level)
    end)

    it("leaves the list out when nothing is pending: an empty Lua table is sent as {}", function()
        local snapshot = {}
        PluginUpdates.add_to_snapshot(snapshot, { checked_at = 1800000000,
            result = { count = 0, checked = 4, failed = 0, plugins = {} } })
        assert.are.equal(0, snapshot.plugin_updates)
        assert.is_nil(snapshot.plugin_update_list)
    end)

    it("adds nothing before the first result, or from a damaged one", function()
        for _, saved in ipairs({ false, {}, { attempted_at = 5 }, { result = "x" }, { result = { count = "many" } } }) do
            local snapshot = {}
            PluginUpdates.add_to_snapshot(snapshot, saved or nil)
            assert.is_nil(next(snapshot))
        end
    end)
end)

describe("PluginUpdates.check without network", function()
    local function online(list)
        local appstore = Fakes.appstore(list, remote())
        local result = PluginUpdates.check(appstore, 1800000000)
        return appstore, result, PluginUpdates.remote(result.remote)
    end

    it("an online check hands back what it found for every matched plugin", function()
        local answers = remote()
        answers["beta.koplugin"] = { version = "2.3", ts = 0 } -- a failed lookup
        answers["gamma.koplugin"] = { ts = 1700000500, err = "HTTP 500" } -- and one with an error
        local result = PluginUpdates.check(Fakes.appstore(installed(), answers), 1800000000)
        local kept = PluginUpdates.remote(result.remote)
        assert.are.same({ remote_repo_ts = 1700000500 }, kept["gamma.koplugin"])
        assert.are.equal("v1.1", kept["alpha.koplugin"].release_tag_name)
        assert.are.equal(1700000000, kept["alpha.koplugin"].release_published_at)
        assert.are.equal("2.3", kept["beta.koplugin"].remote_version)
        assert.is_nil(kept["byhand.koplugin"])
        assert.is_nil(kept["alpha.koplugin"].last_checked) -- only what the comparison reads
    end)

    it("gives the same count and list as the online check it follows, and asks nothing", function()
        local list = installed()
        local appstore, first, kept = online(list)
        local again = PluginUpdates.check(appstore, 1800000100, kept)
        assert.are.equal(first.count, again.count)
        assert.are.same(first.plugins, again.plugins)
        assert.are.equal(3, #appstore.lookups)
        assert.is_nil(again.remote)
    end)

    it("no longer counts an update that has been installed", function()
        local list = installed()
        local _, _, kept = online(list)
        list[1].version = "1.1" -- Alpha updated; a new KOReader, so a new AppStore
        local appstore = Fakes.appstore(list, remote())
        local again = PluginUpdates.check(appstore, 1800000100, kept)
        assert.are.equal(1, again.count)
        assert.are.equal("Gamma", again.plugins[1].name)
        assert.are.equal(0, #appstore.lookups)
    end)

    it("goes by the kept answers alone: not by what AppStore has in memory, and a plugin without one is not counted", function()
        local list = installed()
        local _, _, kept = online(list)
        kept["gamma.koplugin"] = nil
        local appstore = Fakes.appstore(list, remote())
        appstore.updates_state = { remote_info = {
            ["beta.koplugin"] = { release_tag_name = "v9.9", release_published_at = 1 },
            ["gamma.koplugin"] = { remote_version = "9.9" },
        } }
        local again = PluginUpdates.check(appstore, 1800000100, kept)
        assert.are.equal(1, again.count)
        assert.are.equal("Alpha", again.plugins[1].name)
    end)

    it("gives a result when the kept answers are all failed lookups", function()
        local appstore = Fakes.appstore(installed(), remote())
        local again = PluginUpdates.check(appstore, 1800000100, {})
        assert.are.equal(0, again.count)
    end)

    it("makes AppStore scan the plugin folders again", function()
        local class = { _installed_scan_cache = { generation = 3 } }
        class.__index = class
        local appstore = setmetatable(Fakes.appstore(installed(), remote()), class)
        PluginUpdates.check(appstore, 1800000100, {})
        assert.is_nil(class._installed_scan_cache)
    end)
end)

describe("PluginUpdates.remote", function()
    it("keeps the four answers the comparison reads, by type, and nothing else", function()
        local kept = PluginUpdates.remote({
            ["alpha.koplugin"] = { release_tag_name = "v1.1", release_published_at = 5, remote_version = "1.1",
                remote_repo_ts = 6, error = "x", last_checked = 7 },
            ["odd.koplugin"] = { release_tag_name = 11, remote_repo_ts = "soon", remote_version = ("9"):rep(300) },
            [7] = { remote_version = "1" },
            ["text.koplugin"] = "v1",
        })
        assert.are.same({ release_tag_name = "v1.1", release_published_at = 5, remote_version = "1.1",
            remote_repo_ts = 6 }, kept["alpha.koplugin"])
        assert.are.same({}, kept["odd.koplugin"])
        assert.is_nil(kept[7])
        assert.is_nil(kept["text.koplugin"])
    end)

    it("is nil for what is not a table", function()
        assert.is_nil(PluginUpdates.remote(nil))
        assert.is_nil(PluginUpdates.remote("x"))
    end)
end)

describe("PluginUpdates.recheck_due", function()
    local now = 1800000000
    local pending = { count = 1, checked = 3, failed = 0, plugins = { { name = "Alpha" } } }

    it("looks once after KOReader starts, then every RECHECK_EVERY, while something is pending", function()
        local saved = { result = pending, remote = {} }
        assert.is_true(PluginUpdates.recheck_due(saved, nil, now))
        assert.is_false(PluginUpdates.recheck_due(saved, now - 60, now))
        assert.is_true(PluginUpdates.recheck_due(saved, now - PluginUpdates.RECHECK_EVERY, now))
        assert.is_true(PluginUpdates.recheck_due(saved, now + 60, now)) -- the clock went back
    end)

    it("does not look when nothing is pending or no answers were kept", function()
        assert.is_false(PluginUpdates.recheck_due({ result = { count = 0, plugins = {} }, remote = {} }, nil, now))
        assert.is_false(PluginUpdates.recheck_due({ result = pending }, nil, now))
        assert.is_false(PluginUpdates.recheck_due({ remote = {} }, nil, now))
        assert.is_false(PluginUpdates.recheck_due(nil, nil, now))
    end)
end)

describe("PluginUpdates.apply", function()
    local day = 24 * 3600
    local now = 1800000000
    local function alpha() return { name = "Alpha", installed = "1.0", available = "v1.1" } end

    it("an online check replaces the result, its time and the kept answers", function()
        local saved = { attempted_at = now - 5, checked_at = 1, result = { count = 0, checked = 1, failed = 0, plugins = {} } }
        local result = { count = 1, checked = 3, failed = 0, plugins = { alpha() } }
        assert.is_true(PluginUpdates.apply(saved, result, now, { ["alpha.koplugin"] = {} }))
        assert.are.equal(result, saved.result)
        assert.are.equal(now, saved.checked_at)
        assert.is_not_nil(saved.remote["alpha.koplugin"])
        -- the same again: saved, but nothing changed
        assert.is_false(PluginUpdates.apply(saved, { count = 1, checked = 3, failed = 0, plugins = { alpha() } }, now + 9, {}))
        assert.are.equal(now + 9, saved.checked_at)
    end)

    it("a look without network changes only the count and the list", function()
        local kept = { ["alpha.koplugin"] = {} }
        local saved = { attempted_at = now - day, checked_at = now - day + 30, remote = kept,
            result = { count = 2, checked = 5, failed = 2, plugins = { alpha(), { name = "Gamma" } } } }
        local looked = { count = 1, checked = 0, failed = 0, plugins = { { name = "Gamma" } } }
        assert.is_true(PluginUpdates.apply(saved, looked, now))
        assert.are.equal(1, saved.result.count)
        assert.are.equal("Gamma", saved.result.plugins[1].name)
        assert.are.equal(5, saved.result.checked)
        assert.are.equal(2, saved.result.failed)
        assert.are.equal(now - day + 30, saved.checked_at)
        assert.are.equal(kept, saved.remote)
        -- so an incomplete online check is still tried again after a day
        assert.is_true(PluginUpdates.due(saved, now))
        assert.is_false(PluginUpdates.apply(saved, looked, now + 9))
    end)

    it("notices a changed list with the same count", function()
        local saved = { result = { count = 1, checked = 2, failed = 0, plugins = { alpha() } } }
        assert.is_true(PluginUpdates.apply(saved, { count = 1, plugins = { { name = "Gamma" } } }, now))
    end)
end)

describe("PluginUpdates.add_to_snapshot with kept answers", function()
    it("sends the same fields as before: the kept answers stay on the reader", function()
        local snapshot = {}
        PluginUpdates.add_to_snapshot(snapshot, { checked_at = 1800000000,
            remote = { ["alpha.koplugin"] = { release_tag_name = "v1.1" } },
            result = { count = 1, checked = 4, failed = 0, plugins = { { name = "Alpha" } } } })
        local keys = {}
        for key in pairs(snapshot) do keys[#keys + 1] = key end
        table.sort(keys)
        assert.are.same({ "plugin_update_list", "plugin_updates", "plugin_updates_at",
            "plugin_updates_checked", "plugin_updates_failed" }, keys)
    end)
end)
