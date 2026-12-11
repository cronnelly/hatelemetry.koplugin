-- Cliente de webhook do Home Assistant. Builders e parsing são puros (testáveis);
-- a chamada de rede carrega socket.http/ssl.https/ltn12/rapidjson de forma preguiçosa.
local HAWebhook = {}

function HAWebhook.build_url(cfg)
    local protocol = cfg.https == true and "https" or "http"
    return string.format("%s://%s:%d/api/webhook/%s",
        protocol, cfg.host, cfg.port, cfg.webhook_id)
end

-- The webhook_id that ha_config.sample.lua ships with.
local SAMPLE_WEBHOOK_ID = "ColeSeuWebhookIdAqui"

-- Returns ok(boolean), message(string|nil). The message never holds the id.
function HAWebhook.validate(cfg)
    if type(cfg) ~= "table" then return false, "ha_config.lua does not return a table" end
    if type(cfg.host) ~= "string" or cfg.host == "" then return false, "host is empty" end
    if type(cfg.port) ~= "number" then return false, "port must be a number" end
    if type(cfg.webhook_id) ~= "string" or cfg.webhook_id == ""
        or cfg.webhook_id == SAMPLE_WEBHOOK_ID then
        return false, "webhook_id is not set"
    end
    return true, nil
end

-- json_encode: function(table) -> string
function HAWebhook.build_request(cfg, snapshot, json_encode)
    local body = json_encode(snapshot)
    return {
        url = HAWebhook.build_url(cfg),
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
        },
        body = body,
    }
end

-- json_decode: function(string) -> table
-- Retorna sempre uma lista (array) de comandos (pode ser vazia), and whether the
-- reply came from the integration: it always answers with a "commands" list. Third:
-- the reply's "realtime" offer as it came (see rt_proto.lua), or nil.
function HAWebhook.parse_commands(response_body, json_decode)
    if not response_body or response_body == "" then return {}, false end
    local ok, decoded = pcall(json_decode, response_body)
    if not ok or type(decoded) ~= "table" then return {}, false end
    local cmds = decoded.commands
    if type(cmds) ~= "table" then return {}, false end
    return cmds, true, decoded.realtime
end

-- Envia o snapshot e devolve ok(boolean), commands(list), err(string|nil), kind(string|nil),
-- and the reply's "realtime" offer (untrusted, may be nil).
function HAWebhook.post(cfg, snapshot)
    local http = cfg.https == true and require("ssl.https") or require("socket.http")
    local ltn12 = require("ltn12")
    local rapidjson = require("rapidjson")

    local prev_timeout = http.TIMEOUT
    http.TIMEOUT = 6
    local req = HAWebhook.build_request(cfg, snapshot, rapidjson.encode)
    local response_body = {}
    local result, code = http.request{
        url = req.url,
        method = req.method,
        headers = req.headers,
        source = ltn12.source.string(req.body),
        sink = ltn12.sink.table(response_body),
    }
    http.TIMEOUT = prev_timeout

    if result == nil then
        return false, {}, tostring(code), "connection"
    elseif code ~= 200 and code ~= 201 then
        return false, {}, tostring(code) .. " | " .. table.concat(response_body), "http"
    end

    local commands, recognised, offer =
        HAWebhook.parse_commands(table.concat(response_body), rapidjson.decode)
    if not recognised then
        -- Home Assistant answers 200 with an empty body for a webhook id it doesn't know.
        return false, {}, "Home Assistant answered, but not its KOReader integration."
            .. " Check webhook_id.", "reply"
    end
    return true, commands, nil, nil, offer
end

return HAWebhook
