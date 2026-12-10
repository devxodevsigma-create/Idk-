--!strict
--[[
	PlayerData (client)

	This player's saved data, limited to the keys DataService was told to replicate.
	It is the "Data" channel of ReplicatedState; see that module for the full API.

		local PlayerData = require(ReplicatedStorage:WaitForChild("NovaKit").Client.PlayerData)
		PlayerData:WaitForReady()
		print(PlayerData:Get("Settings.Music"))
]]

local ReplicatedState = require(script.Parent.ReplicatedState)

return ReplicatedState.get("Data")
