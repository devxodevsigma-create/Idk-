--!strict
-- Currencies, stored in player data under "Currencies" and replicated to the owner.

local ServerScriptService = game:GetService("ServerScriptService")

local CurrencyService = require(ServerScriptService.NovaKitServer.CurrencyService)
local Data = require(script.Parent.Data)

return CurrencyService.new(Data, {
	Coins = { Leaderstat = true },
	Gems = { Integer = true, Max = 1e9 },
})
