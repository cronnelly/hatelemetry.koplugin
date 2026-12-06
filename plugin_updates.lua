-- How many installed plugins have an update waiting, as the AppStore plugin
-- (omer-faruq/appstore.koplugin) sees it, without opening its menu.
--
-- AppStore keeps what it learns from GitHub in memory only and looks it up on the UI
-- thread, so the lookup runs here in a child process: it calls AppStore's own methods
-- on the child's copy of AppStore and hands back only the count and the names.
-- What GitHub said is kept too, so that between online checks the same comparison can
-- be run again without network, to see that a pending update has been installed.
-- Everything KOReader- or AppStore-shaped arrives through `deps`, so this file is
-- testable with fakes. AppStore's methods are its internals: all of this is guarded,
-- and a missing or renamed method means "no result", never an error.
local PluginUpdates = {}

PluginUpdates.CHECK_EVERY = 3 * 24 * 3600 -- unless the caller says otherwise
PluginUpdates.RETRY_AFTER = 24 * 3600 -- after a check that failed or was incomplete
PluginUpdates.TIMEOUT = 300           -- a child still running after this is killed
PluginUpdates.POLL = 2
PluginUpdates.MAX_LISTED = 20
PluginUpdates.MAX_TEXT = 60
PluginUpdates.RECHECK_EVERY = 15 * 60 -- the look without network, while something is pending
PluginUpdates.MAX_REMOTE = 200

-- Cuts s to n bytes without leaving half a UTF-8 character: Home Assistant refuses a
-- whole check-in whose JSON isn't valid UTF-8.
local function cut(s, n)
    if #s <= n then return s end
    s = s:sub(1, n)
    local tail = s:match("[\192-\255][\128-\191]*$")
    if tail then
        local lead = tail:byte(1)
        local need = (lead >= 240 and 4) or (lead >= 224 and 3) or 2
        if #tail < need then s = s:sub(1, #s - #tail) end
    end
    return s
end

local function text(value)
    if value == nil then return nil end
    return cut((tostring(value):gsub("%c", " ")), PluginUpdates.MAX_TEXT)
end

local function count(value)
    value = tonumber(value)
    if not value or value ~= value or value < 0 then return nil end
    return math.min(math.floor(value), 9999)
end

--- A result in the one shape that is saved and sent, or nil when it isn't a result.
-- Applied when a result comes back from the child and again before every check-in:
-- what this returns must always pass Home Assistant's check.
function PluginUpdates.sanitize(result)
    if type(result) ~= "table" or not count(result.count) then return nil end
    local out = {
        count = count(result.count),
        checked = count(result.checked) or 0,
        failed = count(result.failed) or 0,
        plugins = {},
    }
    if type(result.plugins) == "table" then
        for _, plugin in ipairs(result.plugins) do
            if #out.plugins >= PluginUpdates.MAX_LISTED then break end
            if type(plugin) == "table" and plugin.name ~= nil then
                out.plugins[#out.plugins + 1] = {
                    name = text(plugin.name),
                    installed = text(plugin.installed),
                    available = text(plugin.available),
                }
            end
        end
    end
    return out
end

-- What AppStore's comparison reads of a lookup's answer.
local REMOTE_FIELDS = {
    release_tag_name = "string", release_published_at = "number",
    remote_version = "string", remote_repo_ts = "number",
}

--- What the last online check found, per plugin folder, in the one shape that is
-- saved; nil when it isn't that. Never sent to Home Assistant.
function PluginUpdates.remote(found)
    if type(found) ~= "table" then return nil end
    local out, kept = {}, 0
    for dirname, info in pairs(found) do
        if kept >= PluginUpdates.MAX_REMOTE then break end
        if type(dirname) == "string" and #dirname <= 200 and type(info) == "table" then
            local entry = {}
            for field, kind in pairs(REMOTE_FIELDS) do
                local value = info[field]
                if type(value) == kind and (kind == "number" or #value <= 200) then
                    entry[field] = value
                end
            end
            out[dirname] = entry
            kept = kept + 1
        end
    end
    return out
end

--- The lookup itself. Runs in the child process: it changes AppStore's state, which
-- is the child's own copy there. Returns a result, or nil and a reason.
-- With `cached` (what PluginUpdates.remote() kept of the last online check) nothing is
-- looked up: AppStore compares the installed plugins with those answers.
function PluginUpdates.check(appstore, now, cached)
    if type(appstore) ~= "table" or type(appstore.collectUpdateSummary) ~= "function"
        or type(appstore.fetchRemoteVersionForRecord) ~= "function" then
        return nil, "the AppStore plugin has no update check this plugin knows"
    end
    -- The lookup saves the branch and path it found into AppStore's records.
    appstore.updateInstallRecord = function() end
    -- AppStore remembers its scan of the plugin folders, on its class: look again.
    local class = getmetatable(appstore)
    if type(class) == "table" then class._installed_scan_cache = nil end

    local summary = appstore:collectUpdateSummary()
    local remote_info = appstore.updates_state.remote_info
    local checked, failed, found = 0, 0, {}
    for _, row in ipairs(summary.data) do
        local record, dirname = row.record, row.plugin.dirname
        if record and record.owner and record.repo and dirname and cached then
            remote_info[dirname] = cached[dirname] -- nothing kept for it: not counted
        elseif record and record.owner and record.repo and dirname then
            record.dirname = dirname
            remote_info[dirname] = nil
            local version, timestamp, err = appstore:fetchRemoteVersionForRecord(record)
            checked = checked + 1
            -- No date means GitHub's API didn't answer (rate limit, mostly): the
            -- lookup can still return a version then, read from the repository's
            -- files, and would pass for "no update".
            if err or not tonumber(timestamp) or tonumber(timestamp) <= 0 then
                failed = failed + 1
            end
            local info = remote_info[dirname] or {} -- the lookup may have put the release here
            info.remote_version, info.remote_repo_ts = version, timestamp
            info.error, info.last_checked = err, now
            remote_info[dirname] = info
            found[dirname] = info
        end
    end
    if checked > 0 and failed == checked then
        return nil, "no answer from GitHub for any plugin"
    end

    summary = appstore:collectUpdateSummary()
    local plugins = {}
    for _, row in ipairs(summary.data) do
        if row.has_update then
            local remote = row.remote or {}
            plugins[#plugins + 1] = {
                name = row.plugin.name or row.plugin.dirname,
                installed = row.plugin.version,
                available = remote.release_tag_name or remote.remote_version,
            }
        end
    end
    return { count = summary.updates, checked = checked, failed = failed, plugins = plugins,
        remote = not cached and found or nil }
end

local function child(deps, write_fd)
    -- The child must leave no trace: no settings file is written from here.
    local ok_settings, LuaSettings = pcall(require, "luasettings")
    if ok_settings and type(LuaSettings) == "table" then LuaSettings.flush = function() end end

    local ok, result, reason = pcall(PluginUpdates.check, deps.appstore, deps.now(), deps.cached)
    if not (ok and result) then
        result = { error = tostring((ok and reason) or result) }
    end
    deps.ffiutil.writeToFD(write_fd, deps.json.encode(result), true)
end

--- Starts the lookup in a child process and returns at once with a handle (or nil
-- and a reason). on_done(result, nil, remote) or on_done(nil, reason) is called later,
-- from a scheduled task; `remote` is what an online check found, for the next look
-- without network.
-- deps = { appstore, ffiutil = require("ffi/util"), json = { encode, decode },
--          schedule = function(seconds, fn), now = os.time,
--          cached = saved remote answers: look without network }
function PluginUpdates.run(deps, on_done)
    local pid, read_fd = deps.ffiutil.runInSubProcess(function(_, write_fd)
        child(deps, write_fd)
    end, true)
    if not pid then return nil, tostring(read_fd) end

    local handle = { pid = pid, waited = 0 }
    local function poll()
        if deps.ffiutil.isSubProcessDone(pid) then
            local data = deps.ffiutil.readAllFromFD(read_fd) -- closes it, too
            handle.done = true
            if handle.stopped then return on_done(nil, handle.stopped) end
            local ok, decoded = pcall(deps.json.decode, data)
            if not ok or type(decoded) ~= "table" then
                return on_done(nil, "the check gave no result")
            end
            if decoded.error then return on_done(nil, tostring(decoded.error)) end
            local result = PluginUpdates.sanitize(decoded)
            if not result then return on_done(nil, "the check gave an unexpected result") end
            return on_done(result, nil, PluginUpdates.remote(decoded.remote))
        end
        handle.waited = handle.waited + PluginUpdates.POLL
        if handle.waited >= PluginUpdates.TIMEOUT then
            PluginUpdates.stop(deps, handle, "timed out")
        end
        deps.schedule(PluginUpdates.POLL, poll) -- also after a stop: the child must be collected
    end
    deps.schedule(PluginUpdates.POLL, poll)
    return handle
end

--- Kills a lookup that is still running. on_done(nil, reason) follows from the poll.
function PluginUpdates.stop(deps, handle, reason)
    if handle.done or handle.stopped then return end
    handle.stopped = reason or "stopped"
    deps.ffiutil.terminateSubProcess(handle.pid)
end

--- Whether to check now. saved = { attempted_at, checked_at, result }; `every` is the
-- time between complete checks in seconds (CHECK_EVERY when not given).
function PluginUpdates.due(saved, now, every)
    if type(saved) ~= "table" then return true end
    local attempted = tonumber(saved.attempted_at)
    if not attempted or now < attempted then return true end -- never, or the clock went back
    local checked_at = tonumber(saved.checked_at)
    local complete = checked_at ~= nil and checked_at >= attempted
        and type(saved.result) == "table" and saved.result.failed == 0
    return now - attempted >= (complete and (every or PluginUpdates.CHECK_EVERY) or PluginUpdates.RETRY_AFTER)
end

--- Whether to look again without network: something is pending, the last online
-- check left its answers, and the last look (`last`, nil since KOReader started) was a
-- while ago. It can only find that pending updates were installed, never new ones.
function PluginUpdates.recheck_due(saved, last, now)
    if type(saved) ~= "table" or type(saved.remote) ~= "table" then return false end
    local result = PluginUpdates.sanitize(saved.result)
    if not result or result.count == 0 then return false end
    return not last or now < last or now - last >= PluginUpdates.RECHECK_EVERY
end

local function fingerprint(result)
    result = PluginUpdates.sanitize(result)
    if not result then return "" end
    local parts = { result.count }
    for _, plugin in ipairs(result.plugins) do
        parts[#parts + 1] = table.concat({ plugin.name, plugin.installed or "", plugin.available or "" }, "\1")
    end
    return table.concat(parts, "\2")
end

--- Puts a finished check into `saved`. An online check (`remote` given) replaces the
-- result and its time. A look without network changes only the count and the list:
-- how many were looked up, how many failed and when stay the online check's, which is
-- also what due() goes by. Returns whether the count or the list changed.
function PluginUpdates.apply(saved, result, now, remote)
    local before = fingerprint(saved.result)
    if remote then
        saved.result, saved.remote, saved.checked_at = result, remote, now
    elseif type(saved.result) == "table" then
        saved.result.count, saved.result.plugins = result.count, result.plugins
    end
    return fingerprint(saved.result) ~= before
end

--- Adds the last saved result to a check-in.
function PluginUpdates.add_to_snapshot(snapshot, saved)
    local result = type(saved) == "table" and PluginUpdates.sanitize(saved.result)
    if not result then return end
    snapshot.plugin_updates = result.count
    snapshot.plugin_updates_checked = result.checked
    snapshot.plugin_updates_failed = result.failed
    if tonumber(saved.checked_at) then
        snapshot.plugin_updates_at = os.date("!%Y-%m-%dT%H:%M:%SZ", tonumber(saved.checked_at))
    end
    -- Left out when empty: Lua has one table type, and an empty one is sent as {}.
    if #result.plugins > 0 then snapshot.plugin_update_list = result.plugins end
end

return PluginUpdates
