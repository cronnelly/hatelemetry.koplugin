local Proto = require("rt_proto")

-- A reply as it comes through the proxy: chunked, one write per chunk.
local function chunked(...)
    local out = { "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
        .. "Transfer-Encoding: chunked\r\nVia: 1.1 proxy\r\n\r\n" }
    for _, piece in ipairs({ ... }) do
        out[#out + 1] = string.format("%x\r\n%s\r\n", #piece, piece)
    end
    return table.concat(out)
end

local function names(events)
    local out = {}
    for _, ev in ipairs(events) do
        out[#out + 1] = ev[1] .. (ev[2] ~= nil and (":" .. tostring(ev[2])) or "")
    end
    return table.concat(out, " ")
end

-- Feeds `bytes` in two pieces, cut at `cut`, and names the events.
local function fed(bytes, cut)
    local parser, all = Proto.parser(), {}
    for _, piece in ipairs({ bytes:sub(1, cut), bytes:sub(cut + 1) }) do
        for _, ev in ipairs(parser:feed(piece)) do all[#all + 1] = ev end
    end
    return names(all)
end

describe("Proto.parser", function()
    local stream = chunked(": ok\n\n", ": hb\n\n", "event: ring\ndata: 1\n\n", ": hb\n\n",
        "event: bye\ndata: off\n\n") .. "0\r\n\r\n"
    local want = "head:200 ok hb ring hb bye:off end"

    it("reads a whole stream given at once", function()
        assert.are.equal(want, fed(stream, #stream))
    end)

    it("reads the same from any two pieces", function()
        for cut = 0, #stream do
            assert.are.equal(want, fed(stream, cut))
        end
    end)

    it("reads the same byte by byte", function()
        local parser, all = Proto.parser(), {}
        for i = 1, #stream do
            for _, ev in ipairs(parser:feed(stream:sub(i, i))) do all[#all + 1] = ev end
        end
        assert.are.equal(want, names(all))
    end)

    it("reads two events that share a chunk, and one split over two", function()
        local body = chunked(": ok\n\n: hb\n\neve", "nt: ring\ndata: 1\n", "\n")
        assert.are.equal("head:200 ok hb ring", fed(body, #body))
    end)

    it("reads a stream that isn't chunked", function()
        local plain = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n: ok\n\nevent: ring\ndata: 1\n\n"
        for cut = 0, #plain do
            assert.are.equal("head:200 ok ring", fed(plain, cut))
        end
    end)

    it("says whether the reply is a stream at all", function()
        local head = Proto.parser():feed("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")[1]
        assert.are.same({ "head", 200, true }, head)
        -- Home Assistant's answer to a webhook id it doesn't know: 200, no body.
        head = Proto.parser():feed("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")[1]
        assert.are.same({ "head", 200, false }, head)
        head = Proto.parser():feed("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")[1]
        assert.are.same({ "head", 403, false }, head)
        head = Proto.parser():feed("HTTP/1.1 503 Backend fetch failed\r\nContent-Type: text/html\r\n\r\n<html>")[1]
        assert.are.same({ "head", 503, false }, head)
    end)

    it("needs the blank line before a ring counts", function()
        assert.are.equal("head:200 ok", fed(chunked(": ok\n\n", "event: ring\ndata: 1\n"), 0))
    end)

    it("ignores what it doesn't know", function()
        local body = chunked(": ok\n\n", "event: news\ndata: x\n\n", "retry: 5\n\n", "data: lone\n\n")
        assert.are.equal("head:200 ok", fed(body, 0))
    end)

    it("gives up on garbage, and stays given up", function()
        assert.are.equal("error:not HTTP", fed("SSH-2.0-OpenSSH\r\n\r\n", 0))
        assert.are.equal("head:200 error:bad chunk", fed(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", 0))
        local parser = Proto.parser()
        assert.are.equal("error:no end to the headers", names(parser:feed(string.rep("x", 20000))))
        assert.are.equal("", names(parser:feed("HTTP/1.1 200 OK\r\n\r\n")))
        parser = Proto.parser()
        parser:feed("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n")
        assert.are.equal("error:a line without an end", names(parser:feed(string.rep("x", 70000))))
    end)
end)

describe("Proto.offer", function()
    it("is nil unless the reply offers", function()
        assert.is_nil(Proto.offer(nil))
        assert.is_nil(Proto.offer(true))
        assert.is_nil(Proto.offer("sse"))
    end)

    it("keeps the heartbeat a whole number within bounds", function()
        assert.are.equal(50, Proto.offer({ heartbeat = 50, wait = 50 }).heartbeat)
        assert.are.equal(120, Proto.offer({ heartbeat = 120.7 }).heartbeat)
        assert.are.equal(15, Proto.offer({ heartbeat = 1 }).heartbeat)
        assert.are.equal(15, Proto.offer({ heartbeat = -math.huge }).heartbeat)
        assert.are.equal(540, Proto.offer({ heartbeat = 1e9 }).heartbeat)
        assert.are.equal(50, Proto.offer({ heartbeat = "soon" }).heartbeat)
        assert.are.equal(50, Proto.offer({ heartbeat = 0 / 0 }).heartbeat)
        assert.are.equal(50, Proto.offer({}).heartbeat)
    end)

    it("keeps the long poll's wait within bounds too", function()
        assert.are.equal(50, Proto.offer({}).wait)
        assert.are.equal(120, Proto.offer({ wait = "120" }).wait)
        assert.are.equal(5, Proto.offer({ wait = 0 }).wait)
        assert.are.equal(540, Proto.offer({ wait = 1e9 }).wait)
        assert.are.equal(50, Proto.offer({ wait = "50; reboot" }).wait)
    end)
end)

describe("Proto.poll_request", function()
    it("asks once, with no body, and for the connection to end with the answer", function()
        local cfg = { host = "ha.example.com", port = 443, https = true, webhook_id = "abc123" }
        assert.are.equal("POST /api/webhook/abc123?wait=50 HTTP/1.1\r\nHost: ha.example.com\r\n"
            .. "Content-Length: 0\r\nConnection: close\r\nUser-Agent: hatelemetry.koplugin\r\n\r\n",
            Proto.poll_request(cfg, 50))
    end)
end)

describe("Proto.poll_reply", function()
    local HEAD = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
    local function reply(raw) return { Proto.poll_reply(raw) } end

    it("waits for the headers, then for the end of the answer", function()
        assert.are.same({ nil, false, false, false, nil, false }, reply(""))
        assert.are.same({ nil, false, false, false, nil, false }, reply(HEAD))
        assert.are.same({ 200, false, false, false, nil, false }, reply(HEAD .. "\r\n"))
        assert.are.same({ 200, false, true, false, nil, false }, reply(HEAD .. "\r\n{\"ring\": tr"))
    end)

    it("knows the empty answer Home Assistant gives while it starts", function()
        assert.are.same({ 200, true, false, false, nil, true },
            reply("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nDate: x\r\n\r\n"))
        assert.are.same({ 200, false, false, false, nil, false },
            reply("HTTP/1.1 200 OK\r\nContent-Length: 05\r\n\r\n"))
    end)

    it("reads a ring, no ring and a reason to stop", function()
        assert.are.same({ 200, true, true, true, nil, false }, reply(HEAD .. "\r\n{\"ring\": true}"))
        assert.are.same({ 200, true, true, false, nil, false }, reply(HEAD .. "\r\n{\"ring\":false}"))
        assert.are.same({ 200, true, true, false, "off", false },
            reply(HEAD .. "\r\n{\"ring\": false, \"bye\": \"off\"}"))
    end)

    it("reads an answer that comes in a chunk", function()
        assert.are.same({ 200, true, true, true, nil, false },
            reply(HEAD .. "Transfer-Encoding: chunked\r\n\r\ne\r\n{\"ring\": true}\r\n0\r\n\r\n"))
    end)

    it("is done at the headers of a refusal, and knows what is no answer", function()
        assert.are.same({ 403, true, false, false, nil, false }, reply("HTTP/1.1 403 Forbidden\r\n\r\n"))
        assert.are.same({ 503, true, false, false, nil, false },
            reply("HTTP/1.1 503 Backend fetch failed\r\nContent-Type: text/html\r\n\r\n<html>"))
        -- What Home Assistant says to a check-in with nothing in it: not a long poll.
        assert.are.same({ 200, true, false, false, nil, false }, reply(HEAD .. "\r\n{\"commands\": []}"))
    end)
end)

describe("Proto.step", function()
    local function steps(ladder, outcomes, now)
        local out = {}
        for i, outcome in ipairs(outcomes) do
            local delay = Proto.step(ladder, outcome, (now or 0) + i)
            out[i] = delay == nil and "stop" or delay
        end
        return out
    end

    it("starts on the stream", function()
        assert.are.equal("sse", Proto.ladder().mode)
    end)

    it("falls to long polls at once where there is no stream", function()
        local ladder = Proto.ladder()
        assert.are.same({ 0 }, steps(ladder, { "absent" }))
        assert.are.equal("long_poll", ladder.mode)
    end)

    it("falls to long polls when a stream is cut short twice in a row", function()
        local ladder = Proto.ladder()
        assert.are.same({ 5 }, steps(ladder, { "cut" }))
        assert.are.equal("sse", ladder.mode)
        assert.are.same({ 0 }, steps(ladder, { "cut" }))
        assert.are.equal("long_poll", ladder.mode)
        -- Not in a row: a stream that worked in between.
        ladder = Proto.ladder()
        steps(ladder, { "cut", "worked", "cut" })
        assert.are.equal("sse", ladder.mode)
    end)

    it("stays where it is without a network, waits longer each time, then stops", function()
        local ladder = Proto.ladder()
        assert.are.same({ 5, 10, 20, 40, 80, 160, "stop" },
            steps(ladder, { "network", "network", "network", "network", "network", "network", "network" }))
        assert.are.equal("sse", ladder.mode)
    end)

    it("starts the waits again after it worked, but an hour's failures still count", function()
        local ladder = Proto.ladder()
        assert.are.same({ 5, 10, 0, 5 }, steps(ladder, { "network", "network", "worked", "network" }))
        assert.are.same({ 5, 5, 5, "stop" }, steps(ladder, { "dropped", "dropped", "dropped", "dropped" }))
    end)

    it("forgets failures older than an hour", function()
        local ladder = Proto.ladder()
        steps(ladder, { "network", "network", "network", "network", "network", "network" })
        assert.are.same({ 300 }, steps(ladder, { "network" }, 3600))
    end)

    it("keeps asking, slowly, while Home Assistant is away, and never counts that", function()
        local ladder = Proto.ladder()
        local laters = {}
        for i = 1, 20 do laters[i] = "later" end
        local waits = steps(ladder, laters)
        assert.are.equal(30, waits[1])
        assert.are.equal(300, waits[20])
        assert.are.equal(0, #ladder.failed)
        assert.are.equal("sse", ladder.mode)
    end)

    it("doesn't blame the path for a stream cut by Home Assistant going away", function()
        local ladder = Proto.ladder()
        steps(ladder, { "cut", "later", "cut" })
        assert.are.equal("sse", ladder.mode)
    end)

    it("has nothing below long polls: stops where they aren't there", function()
        local ladder = Proto.ladder()
        assert.are.same({ 0, "stop" }, steps(ladder, { "absent", "absent" }))
    end)

    it("treats a long poll that breaks like a missing network", function()
        local ladder = Proto.ladder()
        assert.are.same({ 0, 0, 5, 10, 0 }, steps(ladder, { "absent", "worked", "cut", "network", "worked" }))
        assert.are.equal("long_poll", ladder.mode)
    end)
end)

describe("a helper started again after one gave up", function()
    local function steps(ladder, outcomes)
        local out = {}
        for i, outcome in ipairs(outcomes) do
            local delay = Proto.step(ladder, outcome, i)
            out[i] = delay == nil and "stop" or delay
        end
        return out
    end

    it("tries the stream once and stops at the first failure", function()
        local ladder = Proto.ladder(true)
        assert.are.equal("sse", ladder.mode)
        assert.are.same({ "stop" }, steps(ladder, { "network" }))
    end)

    it("goes down to one long poll where the stream is absent or cut, and stops if that fails", function()
        local ladder = Proto.ladder(true)
        assert.are.same({ 0, "stop" }, steps(ladder, { "absent", "network" }))
        ladder = Proto.ladder(true)
        assert.are.same({ 0 }, steps(ladder, { "cut" }))
        assert.are.equal("long_poll", ladder.mode)
        assert.are.same({ "stop" }, steps(ladder, { "cut" }))
    end)

    it("is an ordinary helper again once a try worked", function()
        local ladder = Proto.ladder(true)
        assert.are.same({ 0, 5, 10 }, steps(ladder, { "worked", "network", "network" }))
        ladder = Proto.ladder(true)
        assert.are.same({ 0, 0, 5 }, steps(ladder, { "absent", "worked", "network" }))
    end)

    it("still waits, uncounted, while Home Assistant is away", function()
        local ladder = Proto.ladder(true)
        assert.are.same({ 30, 30, "stop" }, steps(ladder, { "later", "later", "network" }))
    end)
end)

describe("Proto.at_check_in", function()
    it("keeps a helper that holds the link as offered", function()
        assert.are.equal("keep", Proto.at_check_in(true, false, 5))
        assert.are.equal("keep", Proto.at_check_in(true, false, 5000))
    end)

    it("replaces a helper when the offer changed", function()
        assert.are.equal("replace", Proto.at_check_in(false, false, 5000))
    end)

    it("starts one that gave up again, for a single try, but not within a minute of its start", function()
        assert.are.equal("retry", Proto.at_check_in(true, true, 60))
        assert.are.equal("retry", Proto.at_check_in(false, true, 300))
        assert.are.equal("keep", Proto.at_check_in(true, true, 59))
    end)
end)

describe("Proto.request", function()
    it("asks for the stream on the webhook", function()
        local cfg = { host = "ha.example.com", port = 443, https = true, webhook_id = "abc123" }
        assert.are.equal("GET /api/webhook/abc123?hb=50 HTTP/1.1\r\nHost: ha.example.com\r\n"
            .. "Accept: text/event-stream\r\nUser-Agent: hatelemetry.koplugin\r\n\r\n",
            Proto.request(cfg, 50))
    end)
end)

describe("Proto.backoff", function()
    it("doubles from 5 seconds to 5 minutes and stays there", function()
        local got = {}
        for n = 1, 9 do got[n] = Proto.backoff(n) end
        assert.are.same({ 5, 10, 20, 40, 80, 160, 300, 300, 300 }, got)
        assert.are.equal(300, Proto.backoff(5000))
    end)
end)

describe("Proto.must_renew", function()
    it("renews before the heartbeat that would come too late", function()
        assert.is_false(Proto.must_renew(500, 50))
        assert.is_true(Proto.must_renew(550, 50))
        assert.is_false(Proto.must_renew(360, 120))
        assert.is_true(Proto.must_renew(480, 120))
    end)
end)

describe("Proto.next_allowed", function()
    it("runs the first ring at once", function()
        assert.are.equal(1000, Proto.next_allowed({}, 1000))
    end)

    it("delays a ring that follows closely, and never drops it", function()
        assert.are.equal(1002, Proto.next_allowed({ 1000 }, 1000))
        assert.are.equal(1002, Proto.next_allowed({ 1000 }, 1001))
        assert.are.equal(1005, Proto.next_allowed({ 1000 }, 1005))
    end)

    it("holds the one past the limit until the first is ten minutes old", function()
        local times = {}
        for i = 1, Proto.BURST do times[i] = 1000 + 3 * i end -- 1003 …
        assert.are.equal(1603, Proto.next_allowed(times, 1300))
        assert.are.equal(Proto.BURST, #times)
        table.remove(times)
        assert.are.equal(1300, Proto.next_allowed(times, 1300))
    end)

    it("forgets check-ins older than the window", function()
        local times = { 100, 200, 5000 }
        assert.are.equal(5002, Proto.next_allowed(times, 5001))
        assert.are.same({ 5000 }, times)
    end)
end)
