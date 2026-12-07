-- Aplica comandos vindos do Home Assistant no Kindle. As dependências do KOReader
-- chegam via `deps` (injeção), então a lógica é testável com fakes.
local Commands = {}

-- deps = {
--   powerd       = Device:getPowerDevice(),
--   network      = NetworkMgr,
--   show_message = function(text, timeout) ... end,  -- exibe InfoMessage
--   request_sync = function() ... end,               -- agenda envio imediato
-- }
function Commands.apply(cmd, deps)
    if type(cmd) ~= "table" or type(cmd.type) ~= "string" then return end

    if cmd.type == "set_frontlight" then
        local v = tonumber(cmd.value)
        if v and deps.powerd and deps.powerd.setIntensity then
            if v > 0 and deps.powerd.turnOnFrontlight then
                pcall(function() deps.powerd:turnOnFrontlight() end)
            end
            pcall(function() deps.powerd:setIntensity(v) end)
        end

    elseif cmd.type == "show_message" then
        if deps.show_message and cmd.text and cmd.text ~= "" then
            pcall(deps.show_message, tostring(cmd.text), cmd.timeout)
        end

    elseif cmd.type == "set_wifi" then
        if deps.network then
            if cmd.value == true and deps.network.turnOnWifi then
                pcall(function() deps.network:turnOnWifi() end)
            elseif cmd.value == false and deps.network.turnOffWifi then
                pcall(function() deps.network:turnOffWifi() end)
            end
        end

    elseif cmd.type == "sync_now" then
        if deps.request_sync then
            pcall(deps.request_sync)
        end

    elseif cmd.type == "set_warmth" then
        local v = tonumber(cmd.value)
        if v and deps.powerd and deps.powerd.setWarmth then
            pcall(function() deps.powerd:setWarmth(v, true) end)
        end

    elseif cmd.type == "set_frontlight_power" then
        if deps.powerd then
            if cmd.value == true and deps.powerd.turnOnFrontlight then
                pcall(function() deps.powerd:turnOnFrontlight() end)
            elseif cmd.value == false and deps.powerd.turnOffFrontlight then
                pcall(function() deps.powerd:turnOffFrontlight() end)
            end
        end

    elseif cmd.type == "page_turn" then
        local rel = tonumber(cmd.value)
        if rel and deps.turn_page then pcall(deps.turn_page, rel) end

    elseif cmd.type == "goto_page" then
        local n = tonumber(cmd.value)
        if n and deps.goto_page then pcall(deps.goto_page, n) end

    elseif cmd.type == "refresh" then
        if deps.refresh then pcall(deps.refresh) end

    elseif cmd.type == "goto_chapter" then
        local rel = tonumber(cmd.value)
        if rel and deps.goto_chapter then pcall(deps.goto_chapter, rel) end

    elseif cmd.type == "toggle_bookmark" then
        if deps.toggle_bookmark then pcall(deps.toggle_bookmark) end

    elseif cmd.type == "set_dark_mode" then
        if deps.set_dark_mode then pcall(deps.set_dark_mode, cmd.value == true) end

    elseif cmd.type == "suspend" then
        if deps.suspend then pcall(deps.suspend) end

    elseif cmd.type == "restart" then
        if deps.restart then pcall(deps.restart) end

    elseif cmd.type == "check_plugin_updates" then
        if deps.check_plugin_updates then pcall(deps.check_plugin_updates) end
    end
end

-- Commands whose result Home Assistant shows as state. The check-in that fetched one
-- said how things were before it; the plugin says it again afterwards. Not page turns
-- (many, and the page number can wait like any page read), not set_wifi (the network
-- coming up checks in by itself), not what ends or suspends KOReader.
Commands.SHOWN = { set_frontlight = true, set_frontlight_power = true, set_warmth = true,
    goto_page = true, goto_chapter = true, toggle_bookmark = true }

--- Applies the list. Returns true when one of them is in Commands.SHOWN.
function Commands.apply_all(cmds, deps)
    if type(cmds) ~= "table" then return false end
    local shown = false
    for _, cmd in ipairs(cmds) do
        Commands.apply(cmd, deps)
        if type(cmd) == "table" and Commands.SHOWN[cmd.type] then shown = true end
    end
    return shown
end

return Commands
