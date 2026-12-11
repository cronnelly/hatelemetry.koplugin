-- The realtime link's helper: a small process of its own that holds one connection to
-- Home Assistant open and sleeps on it. When Home Assistant rings ("commands are
-- waiting"), it writes one input record into the pipe KOReader listens on, and the
-- plugin checks in. KOReader itself never waits on the network for this.
--
-- It tries a stream first (server-sent events), falls back to long polls where the
-- path carries no stream, and goes quiet when neither works: the plugin's timed
-- check-ins are always there. The rules are in rt_proto.lua.
--
-- Started by realtime.lua, from KOReader's folder, with KOReader's own interpreter:
--   ./luajit plugins/hatelemetry.koplugin/rtlink.lua <heartbeat seconds> <wait seconds> [retry]
-- "retry": the helper before this one gave up; this one gets a single try (see Proto.ladder).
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
local offer = Proto.offer({ heartbeat = arg[1], wait = arg[2] })
local heartbeat, wait = offer.heartbeat, offer.wait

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

-- How the link is held right now, for the plugin to tell Home Assistant with its
-- check-ins: through a proxy, Home Assistant can't see a reader leave.
local held
local function hold_as(how)
    if how == held then return end
    held = how
    local file = io.open(Proto.STATE, "w")
    if file then
        file:write(how, "\n")
        file:close()
    end
end

-- Connects and sends one request. Returns the connection, or nil and why.
local function send(request)
    local tcp = socket.tcp()
    tcp:settimeout(10)
    local conn, ok, err = tcp, tcp:connect(cfg.host, cfg.port)
    if ok and cfg.https == true then
        conn, err = require("ssl").wrap(tcp, TLS)
        if conn then
            conn:settimeout(10) -- the wrapped connection doesn't inherit the socket's
            conn:sni(cfg.host)
            ok, err = conn:dohandshake()
        else
            conn, ok = tcp, nil
        end
    end
    if ok then ok, err = conn:send(request) end
    if ok then return conn end
    conn:close()
    return nil, err
end

--- One stream, from connect to its end. Returns how it ended and why: "worked" (we
-- renew it before a proxy cuts it), "off" / "replaced" / "orphan" (leave), or what
-- Proto.step() takes.
local function hold()
    local conn, err = send(Proto.request(cfg, heartbeat))
    if not conn then return "network", err end
    local parser, started, beats, open, outcome, why = Proto.parser(), socket.gettime(), 0, false, nil, nil
    while not outcome do
        -- Bytes come from the socket library's buffer; the wait is in the kernel.
        local byte
        byte, err = conn:receive(1)
        if not byte then break end
        for _, ev in ipairs(parser:feed(byte)) do
            local kind = ev[1]
            if kind == "head" then
                if ev[2] == 403 then
                    outcome = "off"
                elseif ev[2] >= 500 or (ev[2] == 200 and not ev[3]) then
                    -- 200 and no stream: Home Assistant doesn't have the webhook, as
                    -- while it starts. A path that carries no stream doesn't answer so.
                    outcome = "later"
                elseif ev[2] ~= 200 then
                    outcome, why = "absent", "status " .. ev[2]
                end
            elseif kind == "ok" then
                -- From here a silence of two heartbeats means the stream is dead.
                open = true
                conn:settimeout(2 * heartbeat + 10)
                hold_as("sse")
                say("stream open")
            elseif kind == "hb" then
                beats = beats + 1
                if C.getppid() == 1 then
                    outcome = "orphan"
                elseif Proto.must_renew(socket.gettime() - started, heartbeat) then
                    outcome = "worked"
                end
            elseif kind == "ring" then
                ring()
            elseif kind == "bye" then
                outcome = (ev[2] == "off" or ev[2] == "replaced") and ev[2] or "later"
            else -- "end", "error"
                err = ev[2] or "ended"
                break
            end
            if outcome then break end
        end
        if err and not outcome then break end
    end
    conn:close()
    if outcome then return outcome, why end
    if open then return beats >= 2 and "dropped" or "cut", err end
    -- Asked, and no first line in ten seconds: something on the way keeps it back.
    if err == "timeout" or err == "wantread" then return "absent", "no first line" end
    return "network", err
end

--- One long poll. Returns like hold().
local function poll()
    local conn, err = send(Proto.poll_request(cfg, wait))
    if not conn then return "network", err end
    conn:settimeout(wait + 15)
    local raw, status, done, answer, rings, bye, empty = "", nil, false, false, false, nil, false
    while not done do
        local byte
        byte, err = conn:receive(1)
        if not byte then break end
        raw = raw .. byte
        status, done, answer, rings, bye, empty = Proto.poll_reply(raw)
    end
    conn:close()
    if not done then return status and "cut" or "network", err end
    if status == 403 then return "off" end
    if status >= 500 or empty then return "later" end
    if status ~= 200 or not answer then return "absent", "status " .. status end
    hold_as("long_poll")
    say("long poll open")
    if rings then ring() end
    if bye == "off" or bye == "replaced" then return bye end
    return bye and "later" or "worked"
end

local retry = arg[3] == "retry"
local ladder = Proto.ladder(retry)
hold_as("off")
while C.getppid() ~= 1 do -- 1: KOReader is gone and init adopted us
    local mode = ladder.mode
    local outcome, why = (mode == "sse" and hold or poll)()
    if outcome == "off" or outcome == "replaced" or outcome == "orphan" then
        say("leaving (" .. outcome .. ")")
        break
    end
    if outcome ~= "worked" then hold_as("off") end
    local way = mode == "sse" and "stream" or "long poll"
    local delay = Proto.step(ladder, outcome, socket.gettime())
    if not delay then
        -- A retry that fails says nothing: the helper before it said so, and this
        -- happens at every check-in for as long as the path is down.
        if not retry then
            say("giving up until a later check-in (" .. way .. ": " .. tostring(why or outcome) .. ")")
        end
        -- Stays, doing nothing, and says so: the plugin starts another for a single
        -- try at a later check-in, and a fresh one after a sleep and wake.
        hold_as(Proto.GAVE_UP)
        while C.getppid() ~= 1 do socket.sleep(60) end
        break
    elseif ladder.mode ~= mode then
        say("no stream on this path (" .. tostring(why or outcome) .. "), using long polls")
    elseif outcome == "later" then
        say("Home Assistant is away, trying again later")
    elseif outcome ~= "worked" then
        say(way .. " lost (" .. tostring(why or outcome) .. "), trying again")
    end
    if delay > 0 then socket.sleep(delay) end
end
hold_as("off")
