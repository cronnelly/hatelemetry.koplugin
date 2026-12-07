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
