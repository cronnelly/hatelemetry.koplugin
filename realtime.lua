-- The realtime link, KOReader's side: a named pipe that KOReader's input loop waits on
-- like on a touch screen, and the helper process (rtlink.lua) that writes a "ring" into
-- it when Home Assistant has commands waiting. Nothing here polls: with no ring,
-- KOReader does no work for the link at all.
--
-- KOReader's modules are loaded only when the link is first used: a reader that is
-- never offered it runs none of this.
local Proto = require("rt_proto")

local Realtime = {}

-- One per KOReader process, across the plugin objects KOReader makes and drops.
local state = { started = 0 }
-- A helper that ended by itself is not started again sooner than this (seconds).
local RESTART_GAP = 60

--- Whether this KOReader can run the helper: it needs the interpreter as a program.
function Realtime.supported()
    if state.supported == nil then
        state.supported = require("libs/libkoreader-lfs").attributes("./luajit", "mode") == "file"
    end
    return state.supported
end

-- Opens the pipe and has KOReader's input loop read it. Once per process: an input
-- hook can't be taken out again. Returns true, or false and why.
local function listen()
    local Input = require("device").input
    if Input._hatelemetry_ring then return true end
    local ffi = require("ffi")
    local bit = require("bit")
    local lfs = require("libs/libkoreader-lfs")
    local C = ffi.C
    require("ffi/posix_h")
    require("ffi/linux_input_h")
    pcall(ffi.cdef, "int mkfifo(const char *, unsigned int);")

    if lfs.attributes(Proto.FIFO, "mode") == nil then C.mkfifo(Proto.FIFO, 384) end -- 0600
    -- Anything but a pipe would read as "end of file" for ever and spin the input loop.
    if lfs.attributes(Proto.FIFO, "mode") ~= "named pipe" then
        return false, Proto.FIFO .. " is not a pipe"
    end
    -- Read-write, so the pipe always has a writer (us): with none, a read answers
    -- "end of file" at once, for ever.
    local fd = C.open(Proto.FIFO, bit.bor(C.O_RDWR, C.O_NONBLOCK, C.O_CLOEXEC))
    if fd < 0 then return false, "can't open " .. Proto.FIFO end
    local ok, err = pcall(Input.fdopen, Input, fd, Proto.FIFO, "hatelemetry ring")
    if not ok then
        C.close(fd)
        return false, tostring(err)
    end

    -- Sees every raw input event, touches included: two compares and out.
    local EV_KEY, RING = C.EV_KEY, Proto.RING_CODE
    Input:registerEventAdjustHook(function(_, ev)
        if ev.code == RING and ev.type == EV_KEY then pcall(state.on_ring) end
    end)
    Input._hatelemetry_ring = true
    return true
end

--- Whether the helper is running. Collects one that has ended.
function Realtime.running()
    if state.pid and require("ffi/util").isSubProcessDone(state.pid) then state.pid = nil end
    return state.pid ~= nil
end

--- How the link is held right now: "sse", "long_poll" or "off". The helper says so in
-- a file; one that isn't running holds nothing, whatever the file says.
function Realtime.transport()
    if not Realtime.running() then return "off" end
    local file = io.open(Proto.STATE)
    local how = file and file:read("*l")
    if file then file:close() end
    return (how == "sse" or how == "long_poll") and how or "off"
end

-- Whether the running helper says it has stopped trying.
local function gave_up()
    local file = io.open(Proto.STATE)
    local how = file and file:read("*l")
    if file then file:close() end
    return how == Proto.GAVE_UP
end

--- Stops the helper, if there is one.
function Realtime.stop()
    if not state.pid then return end
    local ffiutil = require("ffi/util")
    ffiutil.terminateSubProcess(state.pid) -- SIGKILL, so the wait below is short
    ffiutil.isSubProcessDone(state.pid, true)
    state.pid, state.started = nil, 0
end

--- Makes sure the helper runs, with this heartbeat and long-poll wait. `dir` is the
-- plugin's folder, `on_ring` is called (from the input loop) for each ring, `now` is
-- in seconds.
-- Returns whether it runs, and why not when that is worth a log line.
function Realtime.hold(heartbeat, dir, on_ring, now, wait)
    state.on_ring = on_ring
    wait = wait or Proto.WAIT
    local retry
    if Realtime.running() then
        local what = Proto.at_check_in(heartbeat == state.heartbeat and wait == state.wait,
            gave_up(), now - state.started)
        if what == "keep" then return true end
        retry = what == "retry"
        Realtime.stop()
    end
    if state.broken then return false end
    if now - state.started < RESTART_GAP then return false end
    local ok, why = listen()
    if not ok then
        state.broken = true -- not tried again in this KOReader process
        return false, why
    end

    local ffi = require("ffi")
    local C = ffi.C
    local script = dir .. "/rtlink.lua"
    local pid, err = require("ffi/util").runInSubProcess(function()
        -- KOReader's screen, input devices and files are not the helper's business.
        for fd = 3, 255 do C.close(fd) end
        -- A trailing nil ends the arguments: without "retry" it is the call of old.
        C.execl("./luajit", "luajit", script, tostring(heartbeat), tostring(wait),
            retry and "retry" or ffi.cast("char *", nil), ffi.cast("char *", nil))
    end)
    if not pid then return false, tostring(err) end
    state.pid, state.started, state.heartbeat, state.wait = pid, now, heartbeat, wait
    return true
end

return Realtime
