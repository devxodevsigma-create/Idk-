--!strict
--[[
	StateReplicator

	Mirrors one table per player onto that player's client (and only that player's client).
	DataService uses the "Data" channel for saved data; you can create other channels for
	state that is not saved, such as production rates or active boosts.

		local Session = StateReplicator.new("Session")
		Session:Track(player, state, { "Boosts" }) -- only "Boosts" is ever sent
		state.Boosts.Speed = 2
		Session:Changed(player, "Boosts.Speed")

	Client side: ReplicatedState.get("Session").

	How it works
	  - The client asks for a snapshot once it is listening, so nothing is lost if its
	    scripts start late. Requests that arrive before Track are answered when Track runs.
	  - After the snapshot, Changed only marks paths as dirty. At most `Rate` times a second
	    the latest value of every dirty path is sent in one message. Marking a path many
	    times sends it once; marking a table replaces pending changes inside it.
	  - Only the listed top-level keys are sent. Everything else stays on the server.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local NovaKit = ReplicatedStorage.NovaKit
local Net = require(NovaKit.Net)
local Path = require(NovaKit.Path)

export type Options = {
	Rate: number?, -- maximum sends per second per player (default 20)
}

export type StateReplicator = {
	Channel: string,
	Track: (self: StateReplicator, player: Player, state: { [string]: any }, keys: { string }?) -> (),
	Changed: (self: StateReplicator, player: Player, path: Path.Path) -> (),
	Untrack: (self: StateReplicator, player: Player) -> (),
	IsTracking: (self: StateReplicator, player: Player) -> boolean,
	Destroy: (self: StateReplicator) -> (),
}

type Record = {
	state: { [string]: any },
	keys: { [string]: boolean }?,
	ready: boolean,
	pending: { Path.Segments },
	lastSnapshot: number,
}

type Internal = {
	Channel: string,
	_remote: RemoteEvent,
	_interval: number,
	_elapsed: number,
	_records: { [Player]: Record },
	_requested: { [Player]: boolean },
	_dirty: { [Player]: boolean },
	_connections: { RBXScriptConnection },
}

local DEFAULT_RATE = 20
local MAX_PENDING = 64 -- past this, pending paths collapse to their top-level keys
local SNAPSHOT_COOLDOWN = 5 -- seconds before a client may ask for another full snapshot

local REMOTE_PREFIX = "NovaKitState_"

local channels: { [string]: boolean } = {}

local StateReplicator = {}
StateReplicator.__index = StateReplicator

local function snapshotOf(record: Record): { [string]: any }
	local keys = record.keys
	if keys == nil then
		return record.state
	end
	local snapshot = {}
	for key in keys do
		snapshot[key] = record.state[key]
	end
	return snapshot
end

local function sendSnapshot(self: Internal, player: Player, record: Record)
	table.clear(record.pending)
	self._dirty[player] = nil
	record.ready = true
	record.lastSnapshot = os.clock()
	self._remote:FireClient(player, "snapshot", snapshotOf(record))
end

local function addPending(pending: { Path.Segments }, segments: Path.Segments)
	-- Already covered by a pending ancestor (or the same path): its latest value will be sent.
	for _, existing in pending do
		if Path.isPrefix(existing, segments) then
			return
		end
	end
	-- Pending descendants are superseded by this path.
	local i = 1
	while i <= #pending do
		if Path.isPrefix(segments, pending[i]) then
			pending[i] = pending[#pending]
			pending[#pending] = nil
		else
			i += 1
		end
	end
	if #pending >= MAX_PENDING then
		-- Bound the per-change cost: fall back to sending whole top-level keys.
		local roots: { [Path.Key]: boolean } = { [segments[1]] = true }
		for _, existing in pending do
			roots[existing[1]] = true
		end
		table.clear(pending)
		for root in roots do
			table.insert(pending, table.freeze({ root }))
		end
		return
	end
	table.insert(pending, Path.own(segments))
end

local function flush(self: Internal)
	for player in self._dirty do
		local record = self._records[player]
		if record and record.ready and #record.pending > 0 then
			local patches = table.create(#record.pending)
			for i, segments in record.pending do
				patches[i] = { segments, Path.get(record.state, segments) }
			end
			table.clear(record.pending)
			self._remote:FireClient(player, "patch", patches)
		end
	end
	table.clear(self._dirty)
end

local function onRequest(self: Internal, player: Player)
	local record = self._records[player]
	if record == nil then
		self._requested[player] = true -- answered by Track
		return
	end
	if record.ready and os.clock() - record.lastSnapshot < SNAPSHOT_COOLDOWN then
		return
	end
	sendSnapshot(self, player, record)
end

--[=[
	Creates the replicator for `channel`. Channel names must be unique.
]=]
function StateReplicator.new(channel: string, options: Options?): StateReplicator
	assert(type(channel) == "string" and channel ~= "", "[NovaKit.StateReplicator] channel must be a non-empty string")
	assert(not channels[channel], `[NovaKit.StateReplicator] channel "{channel}" already exists`)
	local rate = if options and options.Rate then options.Rate else DEFAULT_RATE
	assert(rate > 0, "[NovaKit.StateReplicator] Rate must be positive")

	channels[channel] = true

	local remoteName = REMOTE_PREFIX .. channel
	local self: Internal = {
		Channel = channel,
		_remote = Net.Event(remoteName),
		_interval = 1 / rate,
		_elapsed = 0,
		_records = {},
		_requested = {},
		_dirty = {},
		_connections = {},
	}

	table.insert(
		self._connections,
		Net.OnServerEvent(remoteName, { Net.OneOf({ "ready" }) }, function(player)
			onRequest(self, player)
		end, { RateLimit = 1, Burst = 3 })
	)

	table.insert(
		self._connections,
		RunService.Heartbeat:Connect(function(deltaTime: number)
			self._elapsed += deltaTime
			if self._elapsed >= self._interval and next(self._dirty) ~= nil then
				self._elapsed = 0
				flush(self)
			end
		end)
	)

	table.insert(
		self._connections,
		Players.PlayerRemoving:Connect(function(player)
			self._records[player] = nil
			self._requested[player] = nil
			self._dirty[player] = nil
		end)
	)

	return (setmetatable(self, StateReplicator) :: any) :: StateReplicator
end

--[=[
	Starts mirroring `state` to `player`. Only the top-level `keys` are sent (all keys when
	omitted). Calling Track again replaces the previous state and resends a snapshot if the
	client was already listening.
]=]
function StateReplicator.Track(self: Internal, player: Player, state: { [string]: any }, keys: { string }?)
	assert(type(state) == "table", "[NovaKit.StateReplicator] state must be a table")
	local allowed: { [string]: boolean }? = nil
	if keys then
		local set = {}
		for _, key in keys do
			set[key] = true
		end
		allowed = set
	end

	local previous = self._records[player]
	local record: Record = {
		state = state,
		keys = allowed,
		ready = false,
		pending = {},
		lastSnapshot = -math.huge,
	}
	self._records[player] = record
	self._dirty[player] = nil

	if self._requested[player] or (previous and previous.ready) then
		self._requested[player] = nil
		sendSnapshot(self, player, record)
	end
end

--[=[
	Marks the value at `path` (inside the tracked state) as changed. Cheap: nothing is sent
	until the next flush, and paths outside the allowed keys are ignored.
]=]
function StateReplicator.Changed(self: Internal, player: Player, path: Path.Path)
	local record = self._records[player]
	if record == nil or not record.ready then
		return -- the snapshot sent on request will include this change
	end
	local segments = Path.parse(path)
	local keys = record.keys
	if keys then
		local root = segments[1]
		if type(root) ~= "string" or not keys[root] then
			return
		end
	end
	addPending(record.pending, segments)
	self._dirty[player] = true
end

--[=[
	Stops mirroring to `player`. If the client had data it is told to clear it, and it will
	receive a fresh snapshot if Track is called for it again.
]=]
function StateReplicator.Untrack(self: Internal, player: Player)
	local record = self._records[player]
	if record == nil then
		return
	end
	self._records[player] = nil
	self._dirty[player] = nil
	if record.ready and player.Parent == Players then
		self._requested[player] = true
		self._remote:FireClient(player, "clear")
	end
end

function StateReplicator.IsTracking(self: Internal, player: Player): boolean
	return self._records[player] ~= nil
end

function StateReplicator.Destroy(self: Internal)
	for _, connection in self._connections do
		connection:Disconnect()
	end
	table.clear(self._connections)
	table.clear(self._records)
	table.clear(self._requested)
	table.clear(self._dirty)
	channels[self.Channel] = nil
end

return StateReplicator
