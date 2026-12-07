-- The realtime link's helper: a small process of its own that holds one connection to
-- Home Assistant open and sleeps on it. When Home Assistant rings ("commands are
-- waiting"), it writes one input record into the pipe KOReader listens on, and the
-- plugin checks in. KOReader itself never waits on the network for this.
--
-- Started by realtime.lua, from KOReader's folder, with KOReader's own interpreter:
--   ./luajit plugins/hatelemetry.koplugin/rtlink.lua <heartbeat seconds>
-- It reads ha_config.lua itself, so the webhook id is never on a command line.
local dir = arg[0]:match("^(.*)/[^/]*$") or "."
local real_print = print
print = function() end -- luacheck: ignore (setupkoenv.lua says three lines at every start)
if not pcall(dofile, "setupkoenv.lua") then
    package.path = "common/?.lua;frontend/?.lua;" .. package.path
    package.cpath = "common/?.so;libs/?.so;" .. package.cpath
end
print = real_print -- luacheck: ignore
package.path = dir .. "/?.lua;" .. package.path

local ffi = require("ffi")
local C = ffi.C
ffi.cdef[[
struct rtlink_timeval { long tv_sec; long tv_usec; };
struct rtlink_input_event {
    struct rtlink_timeval time; unsigned short type; unsigned short code; int value;
};
int open(const char *, int, ...);
long write(int, const void *, size_t);
int close(int);
int gettimeofday(struct rtlink_timeval *, void *);
int getppid(void);
]]
local socket = require("socket")
local Proto = require("rt_proto")

local ok_cfg, cfg = pcall(require, "ha_debug_config") -- the order main.lua uses
if not ok_cfg then cfg = require("ha_config") end
assert(require("ha_webhook").validate(cfg))
local heartbeat = Proto.offer({ heartbeat = arg[1] }).heartbeat

-- The settings ssl.https uses by default, which is what the plugin's check-ins use.
local TLS = { mode = "client", protocol = "any", verify = "none",
    options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" } }

-- Changes only: this lands in KOReader's log, which is on flash. Never the webhook id.
local said
local function say(text)
    if text == said then return end
    said = text
    print("[HATelemetry]: realtime link - " .. text)
    io.stdout:flush()
end

local function ring()
    -- 1 + 2048 = O_WRONLY | O_NONBLOCK: fails at once if KOReader isn't listening.
    local fd = C.open(Proto.FIFO, 2049)
    if fd < 0 then return end
    local ev = ffi.new("struct rtlink_input_event")
    C.gettimeofday(ev.time, nil)
    ev.type, ev.code, ev.value = 1, Proto.RING_CODE, 1 -- 1 = EV_KEY
    C.write(fd, ev, ffi.sizeof(ev))
    C.close(fd)
end

--- One stream, from connect to its end. Returns how it ended, why, and its heartbeats:
-- "renew" (ours, before a proxy cuts it), "off" / "replaced" / "orphan" (leave),
-- "later" (Home Assistant is away), "failed".
local function hold()
    local tcp = socket.tcp()
    tcp:settimeout(10)
    local conn, ok, err = tcp, tcp:connect(cfg.host, cfg.port)
    if not ok then
        tcp:close()
        return "failed", err, 0
    end
    if cfg.https == true then
        conn, err = require("ssl").wrap(tcp, TLS)
        if not conn then
            tcp:close()
            return "failed", err, 0
        end
        conn:sni(cfg.host)
        ok, err = conn:dohandshake()
    end
    if ok then ok, err = conn:send(Proto.request(cfg, heartbeat)) end

    local parser, started, beats, outcome, why = Proto.parser(), socket.gettime(), 0, nil, nil
    while ok and not outcome do
        -- Bytes come from the socket library's buffer; the wait is in the kernel.
        local byte
        byte, err = conn:receive(1)
        if not byte then break end
        for _, ev in ipairs(parser:feed(byte)) do
            local kind = ev[1]
            if kind == "head" then
                if ev[2] == 403 then
                    outcome = "off"
                elseif ev[2] == 503 then
                    outcome = "later"
                elseif ev[2] ~= 200 or not ev[3] then
                    outcome, why = "failed", "no stream there, status " .. ev[2]
                end
            elseif kind == "ok" then
                -- From here a silence of two heartbeats means the stream is dead.
                conn:settimeout(2 * heartbeat + 10)
                say("stream open")
            elseif kind == "hb" then
                beats = beats + 1
                if C.getppid() == 1 then
                    outcome = "orphan"
                elseif Proto.must_renew(socket.gettime() - started, heartbeat) then
                    outcome = "renew"
                end
            elseif kind == "ring" then
                ring()
            elseif kind == "bye" then
                outcome = (ev[2] == "off" or ev[2] == "replaced") and ev[2] or "later"
            else -- "end", "error"
                outcome, why = "failed", ev[2] or "ended"
            end
            if outcome then break end
        end
    end
    conn:close()
    return outcome or "failed", why or err, beats
end

local failures = 0
while C.getppid() ~= 1 do -- 1: KOReader is gone and init adopted us
    local outcome, why, beats = hold()
    if outcome == "off" or outcome == "replaced" or outcome == "orphan" then
        say("leaving (" .. outcome .. ")")
        break
    elseif outcome == "renew" then
        failures = 0
    else
        if beats >= 2 then failures = 0 end -- it had been working
        failures = failures + 1
        local wait = Proto.backoff(failures)
        if outcome == "later" then
            say("Home Assistant is away, trying again later")
            wait = math.max(30, wait)
        else
            say("stream lost (" .. tostring(why) .. "), trying again")
        end
        socket.sleep(wait)
    end
end
