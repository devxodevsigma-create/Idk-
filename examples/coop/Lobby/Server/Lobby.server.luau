--!strict
--[[
	Lobby place, server. Your map needs at least one Model tagged "NovaLobby" with a Zone
	part (see LobbyService). Everything else here is optional.
]]

local ServerScriptService = game:GetService("ServerScriptService")

local LobbyService = require(ServerScriptService:WaitForChild("NovaCoopServer"):WaitForChild("LobbyService"))

local GAME_PLACE_ID = 0 -- your game place's id (Studio simulates the teleport either way)

local lobbies = LobbyService.new({
	PlaceId = GAME_PLACE_ID,
	-- The defaults match the brief: sizes 1-6, the leader confirms first, an 18 second
	-- countdown from the first arrival, early departure when full.
	CanJoin = function(_player, _lobby)
		-- your own rules, e.g. a minimum level or a pass for a special lobby;
		-- return false, "Reason" to refuse (the player gets a Rejected notice)
		return true
	end,
	TeleportData = function(_party)
		-- anything the game server should know; it arrives as Session:GetParty().Custom
		return { Difficulty = "Normal" }
	end,
})

lobbies.PartyDeparting:Connect(function(lobby, party)
	print(`[Lobby] {lobby.Id}: {#party.Members} player(s) leaving`)
end)

lobbies.DepartureFailed:Connect(function(lobby, _party, message)
	warn(`[Lobby] {lobby.Id}: departure failed ({message}); the party was released`)
end)

lobbies:Start()
