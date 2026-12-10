--!strict
-- The player data service. The DataService object is the module: the Loader calls its
-- Start once every module has been required (so CurrencyService has registered its key).

local ServerScriptService = game:GetService("ServerScriptService")

local DataService = require(ServerScriptService.NovaKitServer.DataService)

return DataService.new({
	StoreName = "NovaKitExample_PlayerData",
	Template = {
		Level = 1,
		Clicks = 0,
		Inventory = {},
		Settings = { Music = true },
		LastLogin = 0, -- not replicated: stays on the server
	},
	Replicate = { "Level", "Clicks", "Inventory", "Settings" },
	Migrations = {
		-- Version 1: an early build stored Settings.Music as "on"/"off".
		function(data)
			if type(data.Settings) == "table" and type(data.Settings.Music) == "string" then
				data.Settings.Music = data.Settings.Music == "on"
			end
		end,
	},
})
