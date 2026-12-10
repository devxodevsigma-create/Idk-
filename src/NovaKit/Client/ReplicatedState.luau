--!strict
--[[
	ReplicatedState (client)

	Read-only copy of a table the server mirrors to this player with StateReplicator.
	`PlayerData` is the "Data" channel (saved data the server chose to replicate).

		local PlayerData = require(ReplicatedStorage.NovaKit.Client.PlayerData)

		PlayerData:Observe("Currencies.Coins", function(coins)
			label.Text = tostring(coins)  -- runs now (once ready) and on every change
		end)

	Values are frozen: tables you get back cannot be modified. Each update copies only the
	tables along the changed path, so unchanged parts keep their identity. That is what makes
	change detection exact and cheap: a listener fires when the value at its path is no longer
	the same value (or the same table) as before.

	Listeners on a path also fire when something above it is replaced (the server sent a
	whole table) or something below it changes (for a listener on a table).
]]

local Net = require(script.Parent.Parent.Net)
local Path = require(script.Parent.Parent.Path)
local Signal = require(script.Parent.Parent.Packages.Signal)

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
}

export type Callback = (value: any, oldValue: any) -> ()

export type ReplicatedState = {
	Channel: string,
	IsReady: (self: ReplicatedState) -> boolean,
	WaitForReady: (self: ReplicatedState, timeout: number?) -> boolean,
	OnReady: (self: ReplicatedState, callback: () -> ()) -> Connection,
	Get: (self: ReplicatedState, path: Path.Path?) -> any,
	Observe: (self: ReplicatedState, path: Path.Path, callback: Callback) -> Connection,
	OnChanged: (self: ReplicatedState, path: Path.Path, callback: Callback) -> Connection,
}

type Listener = {
	segments: Path.Segments,
	signal: Signal.Signal<any, any>,
	count: number,
}

type Internal = {
	Channel: string,
	_root: any,
	_ready: boolean,
	_readySignal: Signal.Signal<>,
	_listeners: { [string]: Listener },
}

local REMOTE_PREFIX = "NovaKitState_"

local ReplicatedState = {}
ReplicatedState.__index = ReplicatedState

local states: { [string]: ReplicatedState } = {}

local function deepFreeze(value: any): any
	if type(value) == "table" and not table.isfrozen(value) then
		for _, child in value do
			deepFreeze(child)
		end
		table.freeze(value)
	end
	return value
end

-- Returns a copy of `node` with `value` placed at segments[index..]; untouched branches are shared.
local function setIn(node: any, segments: Path.Segments, index: number, value: any): any
	local copy = if type(node) == "table" then table.clone(node) else {}
	local key = segments[index]
	if index == #segments then
		copy[key] = value
	else
		copy[key] = setIn(if type(node) == "table" then node[key] else nil, segments, index + 1, value)
	end
	return table.freeze(copy)
end

local function newConnection(disconnect: () -> ()): Connection
	local connection = { Connected = true }
	function connection.Disconnect(this: any)
		if this.Connected then
			this.Connected = false
			disconnect()
		end
	end
	return (connection :: any) :: Connection
end

local function dispatch(self: Internal, oldRoot: any, newRoot: any)
	-- Collect first: listeners may connect or disconnect other listeners while running.
	local toFire: { { signal: Signal.Signal<any, any>, new: any, old: any } } = {}
	for _, listener in self._listeners do
		local old = Path.get(oldRoot, listener.segments)
		local new = Path.get(newRoot, listener.segments)
		if old ~= new then
			table.insert(toFire, { signal = listener.signal, new = new, old = old })
		end
	end
	for _, item in toFire do
		item.signal:Fire(item.new, item.old)
	end
end

local function onMessage(self: Internal, kind: any, payload: any)
	if kind == "snapshot" then
		local oldRoot = self._root
		local newRoot = deepFreeze(if type(payload) == "table" then payload else {})
		self._root = newRoot
		local wasReady = self._ready
		self._ready = true
		dispatch(self, oldRoot, newRoot)
		if not wasReady then
			self._readySignal:Fire()
		end
	elseif kind == "patch" then
		if not self._ready or type(payload) ~= "table" then
			return
		end
		local oldRoot = self._root
		local newRoot = oldRoot
		for _, patch in payload do
			local segments = patch[1]
			if type(segments) == "table" and #segments > 0 then
				newRoot = setIn(newRoot, segments, 1, deepFreeze(patch[2]))
			end
		end
		self._root = newRoot
		dispatch(self, oldRoot, newRoot)
	elseif kind == "clear" then
		local oldRoot = self._root
		self._root = nil
		self._ready = false
		dispatch(self, oldRoot, nil)
	end
end

--[=[
	Returns the mirror for `channel`, creating it on first use. Does not yield: the remote is
	found and the snapshot requested in the background.
]=]
function ReplicatedState.get(channel: string): ReplicatedState
	local existing = states[channel]
	if existing then
		return existing
	end

	local self: Internal = {
		Channel = channel,
		_root = nil,
		_ready = false,
		_readySignal = Signal.new(),
		_listeners = {},
	}
	-- self :: any: the old type solver would otherwise retype self as setmetatable<Internal, ...>
	local state: ReplicatedState = setmetatable(self :: any, ReplicatedState) :: any
	states[channel] = state

	task.spawn(function()
		local remote = Net.Event(REMOTE_PREFIX .. channel)
		remote.OnClientEvent:Connect(function(kind, payload)
			onMessage(self, kind, payload)
		end)
		remote:FireServer("ready")
	end)

	return state
end

function ReplicatedState.IsReady(self: Internal): boolean
	return self._ready
end

--[=[
	Yields until the first snapshot has arrived. Returns false if `timeout` seconds pass first.
]=]
function ReplicatedState.WaitForReady(self: Internal, timeout: number?): boolean
	if self._ready then
		return true
	end
	local thread = coroutine.running()
	local finished = false
	local timer: thread? = nil
	local connection = self._readySignal:Once(function()
		if not finished then
			finished = true
			if timer then
				task.cancel(timer)
			end
			-- Deferred so that Observe/OnReady callbacks for this snapshot run first.
			task.defer(thread, true)
		end
	end)
	if timeout then
		timer = task.delay(timeout, function()
			if not finished then
				finished = true
				connection:Disconnect()
				task.spawn(thread, false)
			end
		end)
	end
	return coroutine.yield()
end

--[=[
	Calls `callback` once the first snapshot has arrived (right away if it already has).
]=]
function ReplicatedState.OnReady(self: Internal, callback: () -> ()): Connection
	if self._ready then
		callback()
		return newConnection(function() end)
	end
	local inner = self._readySignal:Once(callback)
	return newConnection(function()
		inner:Disconnect()
	end)
end

--[=[
	Returns the current value at `path` (the whole state when omitted), or nil before the
	first snapshot. Tables are frozen.
]=]
function ReplicatedState.Get(self: Internal, path: Path.Path?): any
	if path == nil then
		return self._root
	end
	return Path.get(self._root, Path.parse(path))
end

--[=[
	Calls `callback(value, oldValue)` whenever the value at `path` changes, including when the
	first snapshot arrives.
]=]
function ReplicatedState.OnChanged(self: Internal, path: Path.Path, callback: Callback): Connection
	local segments = Path.own(Path.parse(path))
	local key = Path.key(segments)
	local listener = self._listeners[key]
	if listener == nil then
		listener = { segments = segments, signal = Signal.new(), count = 0 }
		self._listeners[key] = listener
	end
	local current = listener :: Listener
	current.count += 1
	local inner = current.signal:Connect(callback)
	return newConnection(function()
		inner:Disconnect()
		current.count -= 1
		if current.count == 0 and self._listeners[key] == current then
			self._listeners[key] = nil
		end
	end)
end

--[=[
	Calls `callback(value, nil)` with the current value as soon as data is available, then
	`callback(value, oldValue)` on every change. The usual way to bind UI to data.
]=]
function ReplicatedState.Observe(self: Internal, path: Path.Path, callback: Callback): Connection
	local segments = Path.own(Path.parse(path))
	local changed: Connection? = nil
	local readyHook: Connection? = nil

	local connection = newConnection(function()
		if readyHook then
			readyHook:Disconnect()
		end
		if changed then
			changed:Disconnect()
		end
	end)

	local function begin()
		if not connection.Connected then
			return
		end
		changed = ReplicatedState.OnChanged(self, segments, callback)
		callback(Path.get(self._root, segments), nil)
	end

	if self._ready then
		begin()
	else
		readyHook = ReplicatedState.OnReady(self, begin)
	end
	return connection
end

return ReplicatedState
