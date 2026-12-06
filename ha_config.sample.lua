-- Copie este arquivo para ha_config.lua e preencha.
-- ha_config.lua é gitignored, então seu webhook_id nunca é commitado.
return {
    host = "homeassistant.example.com",  -- your Home Assistant's address, without https://
    port = 443,
    https = true,  -- true se o HA usa HTTPS; recomendado fora da LAN confiável

    -- Pegue a URL no HA ao adicionar a integração KOReader; cole só o id final aqui.
    -- Ex.: URL = https://.../api/webhook/AbC123  ->  webhook_id = "AbC123"
    webhook_id = "ColeSeuWebhookIdAqui",
}
