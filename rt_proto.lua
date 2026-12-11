-- The realtime link's rules, with no KOReader and no network in them, so they can be
-- tested anywhere. Used by the plugin (main.lua, realtime.lua) and by the helper
-- process that holds the connection (rtlink.lua).
local Proto = {}

-- The helper wakes KOReader by writing one input record with this key code, which
-- KOReader maps to nothing, into this named pipe.
Proto.RING_CODE = 20131
Proto.FIFO = "/tmp/hatelemetry.ring"
-- The helper writes here how it holds the link right now: "sse", "long_poll" or "off",
-- or GAVE_UP once it has stopped trying (which the plugin reports as "off").
Proto.STATE = "/tmp/hatelemetry.link"
Proto.GAVE_UP = "gave_up"

Proto.HEARTBEAT = 50
-- A long poll, the second way: one request that Home Assistant answers on a ring, or
-- empty after this many seconds.
Proto.WAIT = 50
-- A stream that opens and is cut before its second heartbeat, this often in a row,
-- is a path that doesn't carry streams: the helper falls back to long polls.
Proto.CUTS = 2
-- Failed tries in an hour before the helper stops trying. The plugin then starts one
-- again at a check-in, at most this often (seconds), for a single try down the ladder.
Proto.BUDGET = 6
Proto.RETRY_GAP = 60
-- Proxies end a response after a while (Varnish's default: 600 s). The helper opens a
-- new stream by itself once the next heartbeat would land past this.
Proto.MAX_AGE = 590
-- Check-ins started by a ring: at least this far apart, and no more than BURST in WINDOW.
Proto.MIN_GAP = 2
Proto.BURST = 60 -- a page-turn button used for reading stays well under this
Proto.WINDOW = 600

--- What a check-in's reply offers, made safe: { heartbeat = seconds, wait = seconds },
-- or nil for none.
function Proto.offer(raw)
    if type(raw) ~= "table" then return nil end
    local heartbeat = tonumber(raw.heartbeat)
    if not heartbeat or heartbeat ~= heartbeat then heartbeat = Proto.HEARTBEAT end
    local wait = tonumber(raw.wait)
    if not wait or wait ~= wait then wait = Proto.WAIT end
    return { heartbeat = math.floor(math.max(15, math.min(540, heartbeat))),
        wait = math.floor(math.max(5, math.min(540, wait))) }
end

--- The request that opens the stream.
function Proto.request(cfg, heartbeat)
    return string.format(
        "GET /api/webhook/%s?hb=%d HTTP/1.1\r\nHost: %s\r\nAccept: text/event-stream\r\n"
        .. "User-Agent: hatelemetry.koplugin\r\n\r\n",
        cfg.webhook_id, heartbeat, cfg.host)
end

--- The request for one long poll.
function Proto.poll_request(cfg, wait)
    return string.format(
        "POST /api/webhook/%s?wait=%d HTTP/1.1\r\nHost: %s\r\nContent-Length: 0\r\n"
        .. "Connection: close\r\nUser-Agent: hatelemetry.koplugin\r\n\r\n",
        cfg.webhook_id, wait, cfg.host)
end

--- Reads what has arrived of a long poll's reply. Returns its status (nil until the
-- headers are complete), whether nothing more needs reading, whether it is a long
-- poll's answer at all, whether it rings, the reason if it says to stop, and whether
-- it is empty: Home Assistant answers 200 with nothing for a webhook it doesn't have,
-- which is what it does while it starts.
-- The answer is one small flat object, so no JSON or chunk decoding is needed.
function Proto.poll_reply(raw)
    local head_end = raw:find("\r\n\r\n", 1, true)
    local status = head_end and tonumber(raw:match("^HTTP/%d%.%d (%d%d%d)"))
    if not status then return nil, false, false, false, nil, false end
    local body = raw:sub(head_end + 4)
    local empty = raw:sub(1, head_end + 1):lower():find("\r\ncontent%-length:%s*0\r\n") ~= nil
    local done = status ~= 200 or empty or body:find("}", 1, true) ~= nil
    return status, done, body:find('"ring"', 1, true) ~= nil,
        body:find('"ring"%s*:%s*true') ~= nil, body:match('"bye"%s*:%s*"(%a+)"'), empty
end

--- The ladder the helper stands on: the stream first, long polls second, and below
-- that nothing but the timed check-ins. It starts at the top every time it starts.
-- `retry`: the helper before this one gave up. This one gets a single try: the stream,
-- one long poll if the stream is absent or cut, and it stops at the first failure.
-- A try that works makes it an ordinary helper.
function Proto.ladder(retry)
    return { mode = "sse", cuts = 0, tries = 0, failed = {}, retry = retry and true or nil }
end

--- What the plugin does at a check-in with a helper that runs: "keep" it, "replace" it
-- (the offer changed), or "retry" (it gave up: start another for a single try).
-- `age` is the seconds since it started.
function Proto.at_check_in(same_offer, gave_up, age)
    if gave_up and age >= Proto.RETRY_GAP then return "retry" end
    if same_offer or gave_up then return "keep" end
    return "replace"
end

--- What to do after one try on the ladder ended. `outcome` is one of
--   "worked"   it held and ended the normal way (a renewed stream, an answered poll)
--   "dropped"  it had been working, then broke
--   "later"    Home Assistant said it is away
--   "network"  no connection came about
--   "absent"   this way isn't there: a refusal, or no first line through a proxy
--   "cut"      it started and was cut short
-- Returns the seconds to wait before the next try, or nil: stop trying. `l.mode`
-- says which way the next try goes.
function Proto.step(l, outcome, now)
    if outcome == "worked" then
        l.tries, l.cuts, l.retry = 0, 0, nil
        return 0
    elseif outcome == "later" then
        -- Not counted: Home Assistant will be back, and asking is cheap at this pace.
        -- A stream cut by Home Assistant going away says nothing about the path.
        l.tries, l.cuts = l.tries + 1, 0
        return math.max(30, Proto.backoff(l.tries))
    elseif outcome == "absent" or (outcome == "cut" and l.cuts + 1 >= (l.retry and 1 or Proto.CUTS)) then
        if l.mode ~= "sse" and outcome == "absent" then return nil end
        if l.mode == "sse" then
            l.mode, l.tries, l.cuts = "long_poll", 0, 0
            return 0
        end
    end
    if outcome == "dropped" then l.tries, l.cuts = 0, 0 end
    if outcome == "cut" then l.cuts = l.cuts + 1 end
    l.tries = l.tries + 1
    while l.failed[1] and l.failed[1] <= now - 3600 do table.remove(l.failed, 1) end
    l.failed[#l.failed + 1] = now
    if l.retry or #l.failed > Proto.BUDGET then return nil end
    return Proto.backoff(l.tries)
end

--- Seconds to wait before the nth try in a row (1, 2, …): 5 s doubling to 5 minutes.
function Proto.backoff(n)
    return math.min(300, 5 * 2 ^ math.min(n - 1, 10))
end

--- True once a stream this old must be replaced, before a proxy cuts it.
function Proto.must_renew(age, heartbeat)
    return age + heartbeat >= Proto.MAX_AGE
end

--- When the next check-in for a ring may run. `times` holds the earlier ones, oldest
-- first, and loses those older than the window.
function Proto.next_allowed(times, now)
    while times[1] and times[1] <= now - Proto.WINDOW do table.remove(times, 1) end
    local at = now
    if times[#times] then at = math.max(at, times[#times] + Proto.MIN_GAP) end
    if #times >= Proto.BURST then
        at = math.max(at, times[#times - Proto.BURST + 1] + Proto.WINDOW)
    end
    return at
end

--- A parser for the reply to Proto.request. Give :feed() the bytes as they arrive, in
-- pieces of any size; it returns the events they complete, in order:
--   { "head", status, is_stream }   the reply's status and whether it is a stream
--   { "ok" } { "hb" } { "ring" }    first line, heartbeat, "commands are waiting"
--   { "bye", reason }               Home Assistant ends the stream on purpose
--   { "end" }                       the reply is over
--   { "error", why }                not something we understand: give up on it
function Proto.parser()
    local self = { buf = "", text = "", phase = "head", chunked = false }
    local events

    local function emit(...) events[#events + 1] = { ... } end

    local function lines()
        while true do
            local stop = self.text:find("\n", 1, true)
            if not stop then return end
            local line = self.text:sub(1, stop - 1):gsub("\r$", "")
            self.text = self.text:sub(stop + 1)
            if line == "" then
                if self.event == "ring" then
                    emit("ring")
                elseif self.event == "bye" then
                    emit("bye", self.data or "")
                end
                self.event, self.data = nil, nil
            elseif line == ": ok" then
                emit("ok")
            elseif line:sub(1, 1) == ":" then
                emit("hb")
            elseif line:sub(1, 7) == "event: " then
                self.event = line:sub(8)
            elseif line:sub(1, 6) == "data: " then
                self.data = line:sub(7)
            end
        end
    end

    local function head()
        local stop = self.buf:find("\r\n\r\n", 1, true)
        if not stop then return false end
        local block = self.buf:sub(1, stop + 1):lower()
        self.buf = self.buf:sub(stop + 4)
        local status = tonumber(block:match("^http/%d%.%d (%d%d%d)"))
        if not status then
            emit("error", "not HTTP")
            self.phase = "dead"
            return false
        end
        self.chunked = block:find("\r\ntransfer%-encoding:[^\r]*chunked") ~= nil
        emit("head", status, block:find("\r\ncontent%-type: *text/event%-stream") ~= nil)
        self.phase = "body"
        return true
    end

    -- One step of a chunked body; false when it needs more bytes.
    local function chunk()
        if not self.need then
            local stop = self.buf:find("\r\n", 1, true)
            if not stop then return false end
            local size = tonumber(self.buf:sub(1, stop - 1):match("^%s*(%x+)") or "", 16)
            self.buf = self.buf:sub(stop + 2)
            if not size or size == 0 then
                -- Said after the lines that came before it.
                self.last = size and { "end" } or { "error", "bad chunk" }
                self.phase = "dead"
                return false
            end
            self.need = size
        end
        if #self.buf < self.need + 2 then return false end
        self.text = self.text .. self.buf:sub(1, self.need)
        self.buf = self.buf:sub(self.need + 3)
        self.need = nil
        return true
    end

    function self:feed(bytes)
        events = {}
        if self.phase == "dead" then return events end
        self.buf = self.buf .. bytes
        if self.phase == "head" and not head() then
            if self.phase == "head" and #self.buf > 16384 then
                emit("error", "no end to the headers")
                self.phase = "dead"
            end
            return events
        end
        if self.chunked then
            while self.phase == "body" and chunk() do end
        else
            self.text, self.buf = self.text .. self.buf, ""
        end
        lines()
        if self.last then events[#events + 1] = self.last end
        if self.phase == "body" and #self.buf + #self.text > 65536 then
            emit("error", "a line without an end")
            self.phase = "dead"
        end
        return events
    end

    return self
end

return Proto
