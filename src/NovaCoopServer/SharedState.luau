--!strict
--[[
	SharedState

	One table mirrored to a group of players (everyone in a session, or everyone in the
	server) using NovaKit's StateReplicator. StateReplicator mirrors per player; this keeps the
	group and fans every change out to it, so the lobby, session and progression systems
	don't each repeat that bookkeeping.

		local shared = SharedState.new("NovaCoopSession", { State = "Waiting", Members = {} })
		shared:Add(player)
		shared.State.State = "Running"
		shared:Changed("State")

	Client side: ReplicatedState.get(channel) from NovaKit (the NovaCoop client modules do
	this for you).

	Values must survive a RemoteEvent: string keys or plain arrays, no mixed tables, no
	functions. Use tostring(userId) for keys that are user ids.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local NovaKit = ReplicatedStorage.NovaKit
local Path = require(NovaKit.Path)
local StateReplicator = require(ServerScriptService.NovaKitServer.StateReplicator)

export type Options = {
	Everyone: boolean?, -- mirror to every player in the server, including future ones
	Rate: number?, -- maximum sends per second per player (default 20)
}

local SharedState = {}
SharedState.__index = SharedState

type Fields = {
	Channel: string,
	State: { [string]: any },
	_replicator: StateReplicator.StateReplicator,
	_players: { [Player]: boolean },
	_connections: { RBXScriptConnection },
	_destroyed: boolean,
}

export type SharedState = typeof(setmetatable({} :: Fields, SharedState))

--[=[
	Creates the mirror for `channel` (must be unique in the server) with `state` as its table.
]=]
function SharedState.new(channel: string, state: { [string]: any }, options: Options?): SharedState
	local self = setmetatable(
		{
			Channel = channel,
			State = state,
			_replicator = StateReplicator.new(channel, { Rate = options and options.Rate }),
			_players = {},
			_connections = {},
			_destroyed = false,
		} :: Fields,
		SharedState
	)

	table.insert(
		self._connections,
		Players.PlayerRemoving:Connect(function(player: Player)
			self._players[player] = nil
		end)
	)
	if options and options.Everyone then
		table.insert(
			self._connections,
			Players.PlayerAdded:Connect(function(player: Player)
				self:Add(player)
			end)
		)
		for _, player in Players:GetPlayers() do
			self:Add(player)
		end
	end
	return self
end

--[=[ Starts mirroring the table to `player`. Does nothing if they already receive it. ]=]
function SharedState.Add(self: SharedState, player: Player)
	if self._destroyed or self._players[player] or player.Parent ~= Players then
		return
	end
	self._players[player] = true
	self._replicator:Track(player, self.State)
end

--[=[ Stops mirroring to `player`; their client's copy is cleared. ]=]
function SharedState.Remove(self: SharedState, player: Player)
	if not self._players[player] then
		return
	end
	self._players[player] = nil
	self._replicator:Untrack(player)
end

function SharedState.Has(self: SharedState, player: Player): boolean
	return self._players[player] == true
end

function SharedState.GetPlayers(self: SharedState): { Player }
	local list = {}
	for player in self._players do
		table.insert(list, player)
	end
	return list
end

--[=[
	Marks the value at `path` as changed for everyone in the group. Call it after every
	write; nothing is sent until the next replication step, and repeated marks are merged.
]=]
function SharedState.Changed(self: SharedState, path: Path.Path)
	for player in self._players do
		self._replicator:Changed(player, path)
	end
end

--[=[ Swaps in a new table and sends everyone a fresh snapshot of it (for resets). ]=]
function SharedState.Replace(self: SharedState, state: { [string]: any })
	self.State = state
	for player in self._players do
		self._replicator:Track(player, state)
	end
end

function SharedState.Destroy(self: SharedState)
	if self._destroyed then
		return
	end
	self._destroyed = true
	for _, connection in self._connections do
		connection:Disconnect()
	end
	self._replicator:Destroy()
	table.clear(self._players)
end

return SharedState
