-- Stand-ins shared by the plugin-update specs: an AppStore with the same shape as the
-- real one's update check, KOReader's child-process helpers, and a JSON module.
local Fakes = {}

--- installed: list of { dirname, name, version, owner, repo } (no owner = not matched
-- with a repository). remote[dirname] = { release, version, ts, err }: what a lookup
-- returns; `release` is a tag the lookup leaves in AppStore's state, as the real one does.
function Fakes.appstore(installed, remote)
    local store = { record_writes = 0, lookups = {} }
    function store:updateInstallRecord() self.record_writes = self.record_writes + 1 end
    function store:collectUpdateSummary()
        self.updates_state = self.updates_state or { remote_info = {} }
        local data, updates = {}, 0
        for _, plugin in ipairs(installed) do
            local info = self.updates_state.remote_info[plugin.dirname]
            local has_update = false
            if plugin.owner and info then
                if info.release_tag_name then
                    has_update = info.release_tag_name ~= "v" .. plugin.version
                elseif info.remote_version then
                    has_update = info.remote_version ~= plugin.version
                end
            end
            if has_update then updates = updates + 1 end
            data[#data + 1] = {
                plugin = { dirname = plugin.dirname, name = plugin.name, version = plugin.version },
                record = plugin.owner and { owner = plugin.owner, repo = plugin.repo } or nil,
                remote = info,
                has_update = has_update,
            }
        end
        return { updates = updates, data = data }
    end
    function store:fetchRemoteVersionForRecord(record)
        local answer = remote[record.dirname]
        self.lookups[#self.lookups + 1] = record.dirname
        self:updateInstallRecord(record.dirname, { branch = "main" })
        if answer.release then
            self.updates_state.remote_info[record.dirname] =
                { release_tag_name = answer.release, release_published_at = answer.ts }
        end
        return answer.version, answer.ts, answer.err
    end
    return store
end

--- KOReader's ffi/util, as far as the check uses it. The "child" runs at once, in
-- this process; it counts as finished after `polls_until_done` looks (default 0).
function Fakes.ffiutil(opts)
    opts = opts or {}
    local util = { written = nil, killed = false, looks = 0, closed = false }
    function util.runInSubProcess(func, with_pipe)
        if opts.fork_fails then return false, "fork failed: no memory" end
        assert(with_pipe == true)
        if not opts.child_hangs then func(4242, 7) end
        return 4242, 8
    end
    function util.writeToFD(fd, data, close_fd)
        assert(fd == 7 and close_fd == true)
        util.written = data
    end
    function util.isSubProcessDone(pid)
        assert(pid == 4242)
        util.looks = util.looks + 1
        if util.killed then return true end
        return not opts.child_hangs and util.looks > (opts.polls_until_done or 0)
    end
    function util.readAllFromFD(fd)
        assert(fd == 8)
        util.closed = true
        return util.written or ""
    end
    function util.terminateSubProcess(pid)
        assert(pid == 4242)
        util.killed = true
    end
    return util
end

--- A JSON module that hands tables through by reference.
function Fakes.json()
    local box = {}
    return {
        encode = function(value) box[#box + 1] = value; return "json:" .. #box end,
        decode = function(str)
            local index = tonumber(tostring(str):match("^json:(%d+)$"))
            if not index then error("not JSON") end
            return box[index]
        end,
    }
end

--- A scheduler: tasks pile up, run() runs the ones waiting now (not those they add).
function Fakes.scheduler()
    local sched = { tasks = {} }
    function sched.schedule(seconds, fn) sched.tasks[#sched.tasks + 1] = { seconds = seconds, fn = fn } end
    function sched.run()
        local waiting = sched.tasks
        sched.tasks = {}
        for _, task in ipairs(waiting) do task.fn() end
    end
    return sched
end

return Fakes
