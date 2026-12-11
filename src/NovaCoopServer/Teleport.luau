--!strict
--[[
	Teleport

	Moves groups of players between places with the failure handling Roblox recommends, so
	the lobby and the session don't each need their own:

	  - reserved servers use TeleportOptions.ReservedServerId (Roblox deprecated ReserveServer
	    and access codes): the first teleport with a new id creates the server, so a retry with
	    the same id is guaranteed to reach the same server as the rest of the party
	  - TeleportAsync calls that error are retried with a growing delay
	  - a player whose teleport fails after it started (TeleportService.TeleportInitFailed)
	    is retried into the same server: after a pause when Roblox reports "Flooded", soon
	    for a plain "Failure", never for results retrying can't fix (GameFull, Unauthorized...)
	  - a player still here long after a teleport started is reported as failed (Timeout)
	  - Failed fires once per player whose teleport finally failed, so the caller can bring
	    them back into the game

		local result = Teleport.ToReservedServer(GAME_PLACE_ID, players, {
			Data = { Party = partyInfo },
		})
		if not result.Success then
			warn(result.Error)
		end

		Teleport.Failed:Connect(function(player, reason, message)
			-- reason is a TeleportResult name ("Flooded", "GameFull"...), "Timeout" or "Error"
		end)

	Studio
	  Teleports don't work in Studio. While `Teleport.Simulate` is true (the default in Studio)
	  nothing is called: the result has Success = true and Simulated = true and the players
	  stay. The lobby and session use this to let you test their flow in Studio.

	Teleport data
	  Teleport data travels through the client, so treat what arrives as untrusted input:
	  never put secrets in it and validate it on arrival (GetTeleportData helps).
]]

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")

local NovaKit = ReplicatedStorage.NovaKit
local Signal = require(NovaKit.Packages.Signal)

export type Options = {
	Data: { [string]: any }?, -- teleport data (see "Teleport data" above)
	Attempts: number?, -- calls to try before giving up (default Teleport.Attempts)
	ServerId: string?, -- ToReservedServer: reuse this reserved server id instead of a new one
}

export type Result = {
	Success: boolean,
	Simulated: boolean, -- true when nothing was teleported because of Teleport.Simulate
	Players: { Player }, -- the players a teleport was started for
	ServerId: string?, -- ToReservedServer: the ReservedServerId; teleport more players there with it
	Error: string?, -- why it failed
}

type Pending = {
	placeId: number,
	options: TeleportOptions,
	retries: number,
	timeout: thread?,
}

local Teleport = {}

--[=[ Fired once per player whose teleport finally failed: (player, reason, message). ]=]
Teleport.Failed = Signal.new() :: Signal.Signal<Player, string, string>

--[=[ Calls to TeleportAsync before giving up. ]=]
Teleport.Attempts = 3
--[=[ Base delay between attempts in seconds; attempt n waits RetryDelay * n. ]=]
Teleport.RetryDelay = 1
--[=[ How often one player's failed teleport is retried after TeleportInitFailed. ]=]
Teleport.PlayerRetries = 2
--[=[ Seconds to wait before retrying a teleport Roblox reported as Flooded. ]=]
Teleport.FloodDelay = 15
--[=[ Seconds after which a player who is still here is treated as failed. ]=]
Teleport.Timeout = 45
--[=[ Skip real teleports (see "Studio" above). Nil means "only in Studio". ]=]
Teleport.Simulate = nil :: boolean?

-- Results that another attempt can fix. Everything else (GameFull, GameNotFound, GameEnded,
-- Unauthorized) is final.
local RETRYABLE: { [string]: boolean } = { Failure = true, Flooded = true }

local pending: { [Player]: Pending } = {}

local function isSimulated(): boolean
	if Teleport.Simulate ~= nil then
		return Teleport.Simulate
	end
	return RunService:IsStudio()
end

local function present(players: { Player }): { Player }
	local list = {}
	for _, player in players do
		if player.Parent == Players and pending[player] == nil and table.find(list, player) == nil then
			table.insert(list, player)
		end
	end
	return list
end

local function stillHere(players: { Player }): { Player }
	local list = {}
	for _, player in players do
		if player.Parent == Players then
			table.insert(list, player)
		end
	end
	return list
end

local function clearPending(player: Player): Pending?
	local entry = pending[player]
	if entry == nil then
		return nil
	end
	pending[player] = nil
	local timeout = entry.timeout
	if timeout and coroutine.status(timeout) == "suspended" then
		task.cancel(timeout)
	end
	return entry
end

local function fail(player: Player, reason: string, message: string)
	clearPending(player)
	if player.Parent == Players then
		Teleport.Failed:Fire(player, reason, message)
	end
end

local function watch(player: Player, entry: Pending)
	entry.timeout = task.delay(Teleport.Timeout, function()
		if pending[player] == entry then
			entry.timeout = nil
			fail(player, "Timeout", `still in this server {Teleport.Timeout}s after the teleport started`)
		end
	end)
end

-- Calls TeleportAsync until it succeeds or the attempts run out. Players who leave between
-- attempts are dropped from the next one.
local function teleportWithRetries(
	placeId: number,
	players: { Player },
	options: TeleportOptions,
	attempts: number
): (boolean, string?, any)
	local lastError = "no players to teleport"
	for attempt = 1, attempts do
		local group = stillHere(players)
		if #group == 0 then
			return false, "every player left before the teleport", nil
		end
		local ok, result = pcall(TeleportService.TeleportAsync, TeleportService, placeId, group, options)
		if ok then
			return true, nil, result
		end
		lastError = tostring(result)
		if attempt < attempts then
			task.wait(Teleport.RetryDelay * attempt)
		end
	end
	return false, lastError, nil
end

local function start(
	placeId: number,
	players: { Player },
	options: TeleportOptions,
	attempts: number
): (boolean, string?)
	-- Mark them before yielding so nothing else (a lobby) claims them meanwhile.
	for _, player in players do
		local entry: Pending = { placeId = placeId, options = options, retries = 0, timeout = nil }
		pending[player] = entry
	end
	local ok, err = teleportWithRetries(placeId, players, options, attempts)
	for _, player in players do
		local entry = pending[player]
		if entry and entry.options == options then
			if ok and player.Parent == Players then
				watch(player, entry)
			else
				clearPending(player)
			end
		end
	end
	return ok, err
end

local function newResult(success: boolean, simulated: boolean, players: { Player }): Result
	return {
		Success = success,
		Simulated = simulated,
		Players = players,
		ServerId = nil,
		Error = nil,
	}
end

--[=[
	True while a teleport started for `player` has neither succeeded (the player left) nor
	finally failed.
]=]
function Teleport.IsTeleporting(player: Player): boolean
	return pending[player] ~= nil
end

--[=[
	Teleports `players` together into a new reserved server of `placeId` (or the one named by
	`options.ServerId`). Yields. Players who are not in the game or are already teleporting are
	skipped. Players who fail individually afterwards are retried into the same server, then
	reported through Failed.
]=]
function Teleport.ToReservedServer(placeId: number, players: { Player }, options: Options?): Result
	assert(type(placeId) == "number" and placeId > 0, "[NovaCoop.Teleport] placeId must be a positive number")
	local serverId = if options and options.ServerId then options.ServerId else HttpService:GenerateGUID(false)
	local group = present(players)
	if #group == 0 then
		local result = newResult(false, false, group)
		result.Error = "no players to teleport"
		return result
	end
	if isSimulated() then
		local result = newResult(true, true, group)
		result.ServerId = serverId
		return result
	end
	local teleportOptions = Instance.new("TeleportOptions")
	teleportOptions.ReservedServerId = serverId
	if options and options.Data then
		teleportOptions:SetTeleportData(options.Data :: any)
	end
	local attempts = if options and options.Attempts then options.Attempts else Teleport.Attempts
	local ok, err = start(placeId, group, teleportOptions, attempts)
	local result = newResult(ok, false, group)
	result.ServerId = serverId
	result.Error = err
	return result
end

--[=[
	Teleports `players` to a public server of `placeId` (for example back to the lobby place).
	Yields. Same retry and failure handling as ToReservedServer.
]=]
function Teleport.ToPlace(placeId: number, players: { Player }, options: Options?): Result
	assert(type(placeId) == "number" and placeId > 0, "[NovaCoop.Teleport] placeId must be a positive number")
	local group = present(players)
	if #group == 0 then
		local result = newResult(false, false, group)
		result.Error = "no players to teleport"
		return result
	end
	if isSimulated() then
		return newResult(true, true, group)
	end
	local teleportOptions = Instance.new("TeleportOptions")
	if options and options.Data then
		teleportOptions:SetTeleportData(options.Data :: any)
	end
	local attempts = if options and options.Attempts then options.Attempts else Teleport.Attempts
	local ok, err = start(placeId, group, teleportOptions, attempts)
	local result = newResult(ok, false, group)
	result.Error = err
	return result
end

--[=[
	The teleport data `player` arrived with, if it is a table. Pass `sourcePlaceIds` to only
	accept data from teleports that started in one of those places. Server only.
]=]
function Teleport.GetTeleportData(player: Player, sourcePlaceIds: { number }?): { [string]: any }?
	local ok, joinData = pcall(player.GetJoinData, player)
	if not ok or type(joinData) ~= "table" then
		return nil
	end
	local source = joinData.SourcePlaceId
	if sourcePlaceIds and (source == nil or table.find(sourcePlaceIds, source) == nil) then
		return nil
	end
	local data: any = joinData.TeleportData
	return if type(data) == "table" then data else nil
end

--[=[
	True in a reserved server (one created by ToReservedServer), which is
	how a single-place game can tell its lobby servers from its game servers.
]=]
function Teleport.IsReservedServer(): boolean
	return game.PrivateServerId ~= "" and game.PrivateServerOwnerId == 0
end

TeleportService.TeleportInitFailed:Connect(
	function(player: Player, result: Enum.TeleportResult, message: string, _placeId: number, options: TeleportOptions?)
		local entry = pending[player]
		if entry == nil then
			return -- not a teleport this module started
		end
		if result == Enum.TeleportResult.IsTeleporting then
			return -- a teleport is already under way for this player
		end
		local name = result.Name
		if not RETRYABLE[name] or entry.retries >= Teleport.PlayerRetries then
			fail(player, name, message)
			return
		end
		entry.retries += 1
		local timeout = entry.timeout
		if timeout and coroutine.status(timeout) == "suspended" then
			task.cancel(timeout)
		end
		entry.timeout = nil
		task.spawn(function()
			task.wait(if name == "Flooded" then Teleport.FloodDelay else Teleport.RetryDelay)
			if pending[player] ~= entry or player.Parent ~= Players then
				return
			end
			local ok, err = teleportWithRetries(entry.placeId, { player }, options or entry.options, 1)
			if pending[player] ~= entry then
				return
			end
			if ok then
				watch(player, entry)
			else
				fail(player, "Error", err or "teleport failed")
			end
		end)
	end
)

Players.PlayerRemoving:Connect(function(player: Player)
	clearPending(player)
end)

return Teleport
