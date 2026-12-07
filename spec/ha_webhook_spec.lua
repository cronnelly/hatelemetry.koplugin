local HAWebhook = require("ha_webhook")

describe("HAWebhook.build_url", function()
    it("monta a URL do webhook a partir de host/port/https/webhook_id", function()
        local cfg = { host = "homeassistant.99lab.online", port = 443, https = true,
            webhook_id = "abc123" }
        assert.are.equal("https://homeassistant.99lab.online:443/api/webhook/abc123",
            HAWebhook.build_url(cfg))
    end)
    it("usa http quando https=false", function()
        local cfg = { host = "192.168.1.10", port = 8123, https = false,
            webhook_id = "xyz" }
        assert.are.equal("http://192.168.1.10:8123/api/webhook/xyz",
            HAWebhook.build_url(cfg))
    end)
end)

describe("HAWebhook.build_request", function()
    it("monta POST com corpo JSON do snapshot", function()
        local cfg = { host = "h", port = 443, https = true, webhook_id = "id" }
        local snapshot = { battery_level = 80, reading = true }
        local captured
        local req = HAWebhook.build_request(cfg, snapshot, function(t)
            captured = t
            return '{"battery_level":80}'
        end)
        assert.are.equal("POST", req.method)
        assert.are.equal("application/json", req.headers["Content-Type"])
        assert.are.equal(80, captured.battery_level)
        assert.are.equal(tostring(#req.body), req.headers["Content-Length"])
    end)
end)

describe("HAWebhook.parse_commands", function()
    it("extrai a lista de comandos do corpo de resposta", function()
        local body = '{"commands":[{"type":"set_frontlight","value":20}]}'
        local cmds = HAWebhook.parse_commands(body, function(s)
            -- decoder fake: devolve a tabela esperada
            return { commands = { { type = "set_frontlight", value = 20 } } }
        end)
        assert.are.equal(1, #cmds)
        assert.are.equal("set_frontlight", cmds[1].type)
        assert.are.equal(20, cmds[1].value)
    end)
    it("devolve lista vazia quando não há comandos", function()
        local cmds = HAWebhook.parse_commands("{}", function() return {} end)
        assert.are.equal(0, #cmds)
    end)
end)

describe("HAWebhook.parse_commands, second result", function()
    it("says the reply came from the integration when it has a commands list", function()
        local _, recognised = HAWebhook.parse_commands('{"commands":[]}',
            function() return { commands = {} } end)
        assert.is_true(recognised)
    end)
    it("says it did not for an empty body (what HA answers for an unknown webhook id)", function()
        local cmds, recognised = HAWebhook.parse_commands("", function() error("not called") end)
        assert.are.equal(0, #cmds)
        assert.is_false(recognised)
    end)
    it("says it did not for a body that is not JSON or has no commands list", function()
        local _, not_json = HAWebhook.parse_commands("<html>", function() error("bad json") end)
        assert.is_false(not_json)
        local _, no_list = HAWebhook.parse_commands("{}", function() return {} end)
        assert.is_false(no_list)
    end)
end)

describe("HAWebhook.validate", function()
    local good = { host = "ha.example.com", port = 443, https = true, webhook_id = "abc123" }
    local function with(changes)
        local cfg = {}
        for k, v in pairs(good) do cfg[k] = v end
        for k, v in pairs(changes) do cfg[k] = v end
        return cfg
    end

    it("accepts a complete config, and one that still has an old token key", function()
        assert.is_true((HAWebhook.validate(good)))
        assert.is_true((HAWebhook.validate(with{ token = "left over from REST mode" })))
    end)
    it("refuses a missing, empty or sample webhook_id", function()
        local cfg = with{}
        cfg.webhook_id = nil
        assert.is_false((HAWebhook.validate(cfg)))
        assert.is_false((HAWebhook.validate(with{ webhook_id = "" })))
        local ok, msg = HAWebhook.validate(with{ webhook_id = "ColeSeuWebhookIdAqui" })
        assert.is_false(ok)
        assert.are.equal("webhook_id is not set", msg)
    end)
    it("refuses an empty host and a port that is not a number", function()
        assert.is_false((HAWebhook.validate(with{ host = "" })))
        assert.is_false((HAWebhook.validate(with{ port = "443" })))
    end)
    it("refuses a config that is not a table", function()
        assert.is_false((HAWebhook.validate(nil)))
    end)
end)

describe("HAWebhook.parse_commands, third result", function()
    it("is the reply's realtime offer, as it came", function()
        local offer = { heartbeat = 50 }
        local _, _, got = HAWebhook.parse_commands("{}", function()
            return { commands = {}, realtime = offer }
        end)
        assert.are.equal(offer, got)
        local _, _, none = HAWebhook.parse_commands("{}", function() return { commands = {} } end)
        assert.is_nil(none)
    end)
end)

