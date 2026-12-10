--!strict
--[[
	DataService

	Player data on top of ProfileStore (MAD STUDIO). ProfileStore does the hard parts:
	session locking, auto-saving, saving on shutdown and resolving conflicts between servers.
	DataService adds what every game needs around it:

	  - the player lifecycle: start a session on join, end it on leave, kick if loading fails
	  - versioned migrations (run on a copy), then reconcile with the template
	  - path-based writes that validate values, notify listeners and replicate allowed keys
	  - ObservePlayers / WaitForData / OnChanged
	  - other modules registering their own top-level keys (CurrencyService adds "Currencies")

		local Data = DataService.new({
			StoreName = "PlayerData",
			Template = { Level = 1, Settings = { Music = true }, Inventory = {} },
			Replicate = { "Level", "Settings", "Inventory" },
		})
		Data:Start()

		Data:Increment(player, "Level", 1)
		Data:Set(player, "Settings.Music", false)
		Data:Insert(player, "Inventory", { Id = "Sword" })

	Writes return false (or nil) when the player's data is not loaded (still joining,
	leaving, or the session ended), so gameplay code never touches a released profile.
	Programming mistakes (unknown path, value that can't be saved) raise an error at the
	line that caused them.

	Profile keys are KeyPrefix .. UserId ("Player_12345" by default). ProfileStore reads
	profiles saved by the older ProfileService, so an old game can point StoreName and
	KeyPrefix at its existing store and use Migrations to reshape the data.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local NovaKit = ReplicatedStorage.NovaKit
local Path = require(NovaKit.Path)
local Signal = require(NovaKit.Packages.Signal)
local Storable = require(NovaKit.Storable)
local Trove = require(NovaKit.Packages.Trove)

local ProfileStore = require(script.Parent.Packages.ProfileStore)
local StateReplicator = require(script.Parent.StateReplicator)

type Profile = ProfileStore.Profile<any>

export type Config<T> = {
	StoreName: string, -- DataStore name
	Template: T, -- default data for new players; missing keys are filled in for existing ones
	Replicate: { string }?, -- top-level keys sent to the owning client (everything else stays private)
	Migrations: { (data: any) -> ...any }?, -- Migrations[n] upgrades version n-1 to n (mutate data or return a new table)
	KeyPrefix: string?, -- profile key prefix (default "Player_")
	Mock: boolean?, -- use ProfileStore's in-memory mock store (nothing is saved)
	KickMessage: string?, -- shown when data can't be loaded
	ReplicationRate: number?, -- max replication sends per second per player (default 20)
}

export type KeyOptions = {
	Replicate: boolean?,
}

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
}

export type Cleanup = () -> ()

export type DataService<T> = {
	Start: (self: DataService<T>) -> (),
	RegisterKey: (self: DataService<T>, key: string, default: any, options: KeyOptions?) -> (),
	IsLoaded: (self: DataService<T>, player: Player) -> boolean,
	WaitForData: (self: DataService<T>, player: Player, timeout: number?) -> T?,
	GetData: (self: DataService<T>, player: Player) -> T?,
	-- Profile<any>: ProfileStore types Data as T & JSONAcceptable, which stops Luau inferring T from Template
	GetProfile: (self: DataService<T>, player: Player) -> ProfileStore.Profile<any>?,
	Get: (self: DataService<T>, player: Player, path: Path.Path) -> any,
	Set: (self: DataService<T>, player: Player, path: Path.Path, value: any) -> boolean,
	Increment: (self: DataService<T>, player: Player, path: Path.Path, delta: number) -> number?,
	Update: (self: DataService<T>, player: Player, path: Path.Path, transform: (current: any) -> any) -> boolean,
	Insert: (self: DataService<T>, player: Player, path: Path.Path, value: any, index: number?) -> boolean,
	Remove: (self: DataService<T>, player: Player, path: Path.Path, index: number?) -> any,
	ClaimOnce: (self: DataService<T>, player: Player, key: string) -> boolean,
	HasClaimed: (self: DataService<T>, player: Player, key: string) -> boolean,
	OnChanged: (self: DataService<T>, path: Path.Path, callback: (player: Player, value: any) -> ()) -> Connection,
	ObservePlayers: (self: DataService<T>, callback: (player: Player, data: T) -> Cleanup?) -> Connection,
	Destroy: (self: DataService<T>) -> (),
}

type Observer = {
	callback: (Player, any) -> Cleanup?,
	cleanups: { [Player]: Cleanup },
	connected: boolean,
}

type Listener = {
	segments: Path.Segments,
	callback: (Player, any) -> (),
	connected: boolean,
}

type Internal = {
	_storeName: string,
	_template: { [string]: any },
	_replicatedKeys: { [string]: boolean },
	_migrations: { (any) -> ...any },
	_version: number,
	_keyPrefix: string,
	_kickMessage: string,
	_mock: boolean,
	_replicationRate: number?,

	_store: any,
	_replicator: StateReplicator.StateReplicator?,
	_started: boolean,
	_destroyed: boolean,

	_profiles: { [Player]: Profile },
	_loading: { [Player]: boolean },
	_unloading: { [Player]: boolean },
	_leaving: { [Player]: boolean },

	_observers: { Observer },
	_listeners: { Listener },
	_notifyDepth: number,
	_deadListeners: number,

	_loaded: Signal.Signal<Player, any>,
	_trove: Trove.Trove,
}

local VERSION_KEY = "_Version"
local CLAIMS_KEY = "_Claims"
local RESERVED: { [string]: boolean } = { [VERSION_KEY] = true, [CLAIMS_KEY] = true }

local DEFAULT_KICK = "Your data could not be loaded. Please rejoin."
local SESSION_ENDED_KICK = "Your data was opened on another server. Please rejoin."
local OUTDATED_KICK = "This server is running an older version of the game. Please rejoin."

local DataService = {}
DataService.__index = DataService

local warnedTypeMismatch: { [string]: boolean } = {}

-- Utilities ----------------------------------------------------------------------------

local function deepCopy(value: any): any
	if type(value) ~= "table" then
		return value
	end
	local copy = {}
	for key, child in value do
		copy[key] = deepCopy(child)
	end
	return copy
end

local function traceback(message: any): string
	return debug.traceback(tostring(message), 2)
end

local function isFinite(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function isArrayLike(t: { [any]: any }): boolean
	return t[1] ~= nil or next(t) == nil
end

-- Finds the table holding the last key. Returns an error message instead of throwing so the
-- public method can report it at the caller's line.
local function resolve(root: any, segments: Path.Segments): ({ [any]: any }?, Path.Key, string?)
	local node = root
	local count = #segments
	for i = 1, count - 1 do
		local nextNode = node[segments[i]]
		if type(nextNode) ~= "table" then
			local what = if nextNode == nil then "missing" else `a {type(nextNode)}`
			return nil, segments[count], `cannot reach {Path.toString(segments)}: "{segments[i]}" is {what}`
		end
		node = nextNode
	end
	return node, segments[count], nil
end

-- Writing `value` at parent[key] must not turn the parent into a mixed or holey table,
-- because ProfileStore would silently lose part of it on save.
local function checkFits(parent: { [any]: any }, key: Path.Key, value: any, segments: Path.Segments): string?
	if type(key) == "number" then
		if not isArrayLike(parent) then
			return `{Path.toString(segments)}: numeric key on a dictionary`
		end
		local length = #parent
		if value == nil then
			if key ~= length and key <= length then
				return `{Path.toString(segments)}: setting an array element to nil would leave a hole (use Remove)`
			end
		elseif key > length + 1 then
			return `{Path.toString(segments)}: index {key} is past the end of the array ({length})`
		end
	elseif parent[1] ~= nil then
		return `{Path.toString(segments)}: string key on an array`
	end
	return nil
end

local function checkWritable(segments: Path.Segments): string?
	local root = segments[1]
	if type(root) == "string" and RESERVED[root] then
		return `{root} is reserved for DataService`
	end
	return nil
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

local function active(self: Internal, player: Player): Profile?
	local profile = self._profiles[player]
	if profile and profile:IsActive() then
		return profile
	end
	return nil
end

-- Change notification ------------------------------------------------------------------

local function compactListeners(self: Internal)
	if self._deadListeners == 0 or self._notifyDepth > 0 then
		return
	end
	local alive = {}
	for _, listener in self._listeners do
		if listener.connected then
			table.insert(alive, listener)
		end
	end
	self._listeners = alive
	self._deadListeners = 0
end

local function changed(self: Internal, player: Player, data: any, segments: Path.Segments)
	local replicator = self._replicator
	if replicator then
		replicator:Changed(player, segments)
	end
	if #self._listeners == 0 then
		return
	end
	self._notifyDepth += 1
	for _, listener in self._listeners do
		if listener.connected and Path.overlaps(listener.segments, segments) then
			task.spawn(listener.callback, player, Path.get(data, listener.segments))
		end
	end
	self._notifyDepth -= 1
	compactListeners(self)
end

-- Loading and unloading ----------------------------------------------------------------

local function migrate(self: Internal, data: any): (any, string?, boolean?)
	local version = data[VERSION_KEY]
	if version == nil then
		version = 0 -- saved before versioning (or by an older game using ProfileService)
	end
	if type(version) ~= "number" or version % 1 ~= 0 or version < 0 then
		return nil, `invalid {VERSION_KEY} {tostring(version)}`
	end
	if version > self._version then
		return nil, `data is version {version} but this server only knows up to {self._version}`, true
	end
	if version == self._version then
		return data, nil
	end

	-- Work on a copy: if any migration fails the original is saved back untouched.
	local working = deepCopy(data)
	for target = version + 1, self._version do
		local ok, result = pcall(self._migrations[target], working)
		if not ok then
			return nil, `migration {target} failed: {result}`
		end
		if result ~= nil then
			if type(result) ~= "table" then
				return nil, `migration {target} returned a {type(result)} instead of a table`
			end
			working = result
		end
		working[VERSION_KEY] = target
	end

	local storable, problem = Storable.check(working)
	if not storable then
		return nil, `migrated data can't be saved: {problem}`
	end
	return working, nil
end

local function warnTypeMismatches(self: Internal, data: { [string]: any })
	for key, default in self._template do
		local value = data[key]
		if value ~= nil and type(value) ~= type(default) and not warnedTypeMismatch[key] then
			warnedTypeMismatch[key] = true
			warn(
				`[NovaKit.DataService] saved "{key}" is a {type(value)} but the template has a {type(default)}; `
					.. "add a migration to convert it (warned once per key)"
			)
		end
	end
end

local function runObserver(self: Internal, observer: Observer, player: Player, profile: Profile)
	if not observer.connected then
		return
	end
	local ok, result = xpcall(observer.callback, traceback, player, profile.Data)
	if not ok then
		warn(`[NovaKit.DataService] ObservePlayers callback failed for {player.Name}: {result}`)
		return
	end
	if type(result) == "function" then
		if observer.connected and self._profiles[player] == profile and not self._unloading[player] then
			observer.cleanups[player] = result
		else
			-- The player unloaded (or the observer disconnected) while the callback yielded.
			task.spawn(result)
		end
	end
end

local function runCleanup(observer: Observer, player: Player)
	local cleanup = observer.cleanups[player]
	if cleanup then
		observer.cleanups[player] = nil
		local ok, err = xpcall(cleanup :: () -> ...any, traceback)
		if not ok then
			warn(`[NovaKit.DataService] ObservePlayers cleanup failed for {player.Name}: {err}`)
		end
	end
end

-- Runs cleanups while the profile is still active (so they can write final values), then
-- forgets the player. Safe to call more than once.
local function unload(self: Internal, player: Player, profile: Profile)
	if self._profiles[player] ~= profile or self._unloading[player] then
		return
	end
	self._unloading[player] = true
	for _, observer in self._observers do
		runCleanup(observer, player)
	end
	local replicator = self._replicator
	if replicator then
		replicator:Untrack(player)
	end
	self._profiles[player] = nil
	self._unloading[player] = nil
end

-- Kicks the player unless they already left or the server is shutting down (everyone is
-- disconnected then anyway, and the message would be misleading).
local function kick(self: Internal, player: Player, message: string)
	if player.Parent == Players and not self._destroyed and not ProfileStore.IsClosing then
		player:Kick(message)
	end
end

local function load(self: Internal, player: Player)
	if self._destroyed or self._profiles[player] or self._loading[player] then
		return
	end
	self._loading[player] = true

	local key = self._keyPrefix .. tostring(player.UserId)
	local ok, result = pcall(function()
		return self._store:StartSessionAsync(key, {
			Cancel = function()
				return player.Parent ~= Players or self._destroyed
			end,
		})
	end)
	self._loading[player] = nil

	local profile: Profile? = if ok then result else nil
	if not ok then
		warn(`[NovaKit.DataService] could not start a session for {player.Name}: {result}`)
	end

	if profile == nil then
		-- nil also means the player left, or the server is shutting down.
		kick(self, player, self._kickMessage)
		return
	end

	profile:AddUserId(player.UserId) -- GDPR: lets Roblox erasure requests find this key

	local migrated, problem, outdated = migrate(self, profile.Data)
	-- ProfileStore doesn't return a session for a player who already left, but a migration
	-- that yields (they shouldn't) gives the player time to leave or another server time to
	-- take the session.
	if player.Parent ~= Players or self._destroyed or not profile:IsActive() then
		if profile:IsActive() then
			profile:EndSession()
		else
			kick(self, player, SESSION_ENDED_KICK)
		end
		return
	end
	if migrated == nil then
		warn(`[NovaKit.DataService] {player.Name} ({key}): {problem}`)
		profile:EndSession() -- saves the original data back unchanged
		kick(self, player, if outdated then OUTDATED_KICK else self._kickMessage)
		return
	end
	profile.Data = migrated
	profile:Reconcile()
	warnTypeMismatches(self, profile.Data)

	-- ProfileStore fires OnLastSave just before a session's final save, while the profile can
	-- still be written: the player left ("Manual"), another server took the session
	-- ("External") or the server is closing ("Shutdown"). Unloading here runs ObservePlayers
	-- cleanups early enough for their writes to be part of that save.
	profile.OnLastSave:Connect(function()
		unload(self, player, profile)
	end)
	-- Fires after the final save, or when the session was lost without one.
	profile.OnSessionEnd:Connect(function()
		unload(self, player, profile)
		if not self._leaving[player] then
			kick(self, player, SESSION_ENDED_KICK)
		end
	end)

	self._profiles[player] = profile
	local replicator = self._replicator
	if replicator then
		local keys = {}
		for replicatedKey in self._replicatedKeys do
			table.insert(keys, replicatedKey)
		end
		replicator:Track(player, profile.Data, keys)
	end

	for _, observer in table.clone(self._observers) do
		task.spawn(runObserver, self, observer, player, profile)
	end
	self._loaded:Fire(player, profile.Data)
end

local function onPlayerRemoving(self: Internal, player: Player)
	self._leaving[player] = true
	local profile = self._profiles[player]
	if profile then
		unload(self, player, profile)
		profile:EndSession()
	end
	-- Forget the flag once ProfileStore has had a chance to fire OnSessionEnd.
	task.defer(function()
		self._leaving[player] = nil
	end)
end

-- Public API ---------------------------------------------------------------------------

--[=[
	Creates the service. Call Start once every module has registered its keys.
]=]
function DataService.new<T>(config: Config<T>): DataService<T>
	assert(type(config) == "table", "[NovaKit.DataService] config table expected")
	assert(
		type(config.StoreName) == "string" and config.StoreName ~= "",
		"[NovaKit.DataService] StoreName must be a non-empty string"
	)
	assert(type(config.Template) == "table", "[NovaKit.DataService] Template must be a table")

	local storable, problem = Storable.check(config.Template)
	if not storable then
		error(`[NovaKit.DataService] Template can't be saved: {problem}`, 2)
	end

	local template = deepCopy(config.Template) :: any
	for key in RESERVED do
		if template[key] ~= nil then
			error(`[NovaKit.DataService] Template must not contain the reserved key "{key}"`, 2)
		end
	end

	local migrations: { (any) -> ...any } = config.Migrations or {}
	local count = 0
	for index, migration in migrations do
		count += 1
		assert(type(index) == "number", "[NovaKit.DataService] Migrations must be an array")
		assert(type(migration) == "function", `[NovaKit.DataService] Migrations[{index}] must be a function`)
	end
	assert(count == #migrations, "[NovaKit.DataService] Migrations must not have gaps")
	template[VERSION_KEY] = #migrations

	local replicate: { string } = config.Replicate or {}
	local replicatedKeys = {}
	for _, key in replicate do
		assert(type(key) == "string", "[NovaKit.DataService] Replicate entries must be strings")
		assert(not RESERVED[key], `[NovaKit.DataService] "{key}" is reserved and can't be replicated`)
		replicatedKeys[key] = true
	end

	local self: Internal = {
		_storeName = config.StoreName,
		_template = template,
		_replicatedKeys = replicatedKeys,
		_migrations = migrations,
		_version = #migrations,
		_keyPrefix = config.KeyPrefix or "Player_",
		_kickMessage = config.KickMessage or DEFAULT_KICK,
		_mock = config.Mock == true,
		_replicationRate = config.ReplicationRate,

		_store = nil,
		_replicator = nil,
		_started = false,
		_destroyed = false,

		_profiles = {},
		_loading = {},
		_unloading = {},
		_leaving = {},

		_observers = {},
		_listeners = {},
		_notifyDepth = 0,
		_deadListeners = 0,

		_loaded = Signal.new(),
		_trove = Trove.new() :: any, -- the old type solver can't match Trove's generic methods to themselves
	}
	return (setmetatable(self, DataService) :: any) :: DataService<T>
end

--[=[
	Adds a top-level key with a default value, for modules that own part of the data
	(CurrencyService registers "Currencies"). Must be called before Start.
]=]
function DataService.RegisterKey(self: Internal, key: string, default: any, options: KeyOptions?)
	assert(not self._started, "[NovaKit.DataService] RegisterKey must be called before Start")
	assert(type(key) == "string" and key ~= "", "[NovaKit.DataService] key must be a non-empty string")
	assert(not RESERVED[key], `[NovaKit.DataService] "{key}" is reserved`)
	if self._template[key] ~= nil then
		error(`[NovaKit.DataService] key "{key}" is already in the template`, 2)
	end
	local storable, problem = Storable.check(default)
	if not storable or default == nil then
		error(`[NovaKit.DataService] default for "{key}" can't be saved: {problem or "nil"}`, 2)
	end
	self._template[key] = deepCopy(default)
	if options and options.Replicate then
		self._replicatedKeys[key] = true
	end
end

--[=[
	Opens the ProfileStore and starts loading players (including ones already in game).
]=]
function DataService.Start(self: Internal)
	if self._started then
		return
	end
	assert(not self._destroyed, "[NovaKit.DataService] cannot Start after Destroy")
	self._started = true

	for key in self._replicatedKeys do
		if self._template[key] == nil then
			warn(`[NovaKit.DataService] Replicate lists "{key}" but the template has no such key`)
		end
	end

	local store = ProfileStore.New(self._storeName, self._template :: any)
	self._store = if self._mock then store.Mock else store
	self._replicator = StateReplicator.new("Data", { Rate = self._replicationRate })

	self._trove:Connect(Players.PlayerAdded, function(player: Player)
		load(self, player)
	end)
	self._trove:Connect(Players.PlayerRemoving, function(player: Player)
		onPlayerRemoving(self, player)
	end)
	for _, player in Players:GetPlayers() do
		task.spawn(load, self, player)
	end
end

function DataService.IsLoaded(self: Internal, player: Player): boolean
	return active(self, player) ~= nil
end

--[=[
	Yields until the player's data is loaded. Returns nil if the player leaves (or the
	timeout passes) first.
]=]
function DataService.WaitForData(self: Internal, player: Player, timeout: number?): any
	local profile = active(self, player)
	if profile then
		return profile.Data
	end
	if player.Parent ~= Players then
		return nil
	end

	local thread = coroutine.running()
	local finished = false
	local waiting = Trove.new()

	local function finish(result: any)
		if finished then
			return
		end
		finished = true
		waiting:Destroy()
		task.spawn(thread, result)
	end

	waiting:Add(self._loaded:Connect(function(loadedPlayer: Player, data: any)
		if loadedPlayer == player then
			finish(data)
		end
	end))
	waiting:Connect(Players.PlayerRemoving, function(leavingPlayer: Player)
		if leavingPlayer == player then
			finish(nil)
		end
	end)
	if timeout then
		waiting:Add(task.delay(timeout, function()
			finish(nil)
		end))
	end
	return coroutine.yield()
end

--[=[
	The player's live data table, or nil when not loaded. Treat it as read-only: changes made
	directly are saved but are not validated, replicated or reported to listeners.
]=]
function DataService.GetData(self: Internal, player: Player): any
	local profile = active(self, player)
	return if profile then profile.Data else nil
end

--[=[
	The underlying ProfileStore profile, for features DataService doesn't wrap (Save,
	LastSavedData, MessageHandler...). Writes through it bypass validation and replication.
]=]
function DataService.GetProfile(self: Internal, player: Player): any
	return active(self, player)
end

--[=[
	Returns the value at `path`, or nil when missing or not loaded. Tables are the live
	tables: don't modify them directly (use Update).
]=]
function DataService.Get(self: Internal, player: Player, path: Path.Path): any
	local profile = active(self, player)
	if profile == nil then
		return nil
	end
	return Path.get(profile.Data, Path.parse(path))
end

--[=[
	Sets the value at `path` (nil removes a dictionary key). Every table on the way must
	already exist. Returns false when the data isn't loaded.
]=]
function DataService.Set(self: Internal, player: Player, path: Path.Path, value: any): boolean
	local segments = Path.parse(path)
	local reserved = checkWritable(segments)
	if reserved then
		error(`[NovaKit.DataService] {reserved}`, 2)
	end
	local storable, problem = Storable.check(value)
	if not storable then
		error(`[NovaKit.DataService] Set {Path.toString(segments)}: {problem}`, 2)
	end

	local profile = active(self, player)
	if profile == nil then
		return false
	end
	local parent, key, err = resolve(profile.Data, segments)
	if parent == nil then
		error(`[NovaKit.DataService] {err}`, 2)
	end
	local misfit = checkFits(parent, key, value, segments)
	if misfit then
		error(`[NovaKit.DataService] {misfit}`, 2)
	end

	parent[key] = value
	changed(self, player, profile.Data, segments)
	return true
end

--[=[
	Adds `delta` to the number at `path` and returns the new value (nil if not loaded).
]=]
function DataService.Increment(self: Internal, player: Player, path: Path.Path, delta: number): number?
	if not isFinite(delta) then
		error(`[NovaKit.DataService] Increment delta must be a finite number, got {tostring(delta)}`, 2)
	end
	local segments = Path.parse(path)
	local reserved = checkWritable(segments)
	if reserved then
		error(`[NovaKit.DataService] {reserved}`, 2)
	end

	local profile = active(self, player)
	if profile == nil then
		return nil
	end
	local parent, key, err = resolve(profile.Data, segments)
	if parent == nil then
		error(`[NovaKit.DataService] {err}`, 2)
	end
	local current = parent[key]
	if type(current) ~= "number" then
		error(`[NovaKit.DataService] Increment {Path.toString(segments)}: value is {type(current)}, not a number`, 2)
	end
	local result = current + delta
	if not isFinite(result) then
		error(`[NovaKit.DataService] Increment {Path.toString(segments)}: result {result} can't be saved`, 2)
	end

	parent[key] = result
	changed(self, player, profile.Data, segments)
	return result
end

--[=[
	Replaces the value at `path` with `transform(current)`. For tables, the transform may
	modify the table in place and return it. The result is validated before it is stored.
	`transform` must not yield.
]=]
function DataService.Update(self: Internal, player: Player, path: Path.Path, transform: (current: any) -> any): boolean
	local segments = Path.parse(path)
	local reserved = checkWritable(segments)
	if reserved then
		error(`[NovaKit.DataService] {reserved}`, 2)
	end

	local profile = active(self, player)
	if profile == nil then
		return false
	end
	local parent, key, err = resolve(profile.Data, segments)
	if parent == nil then
		error(`[NovaKit.DataService] {err}`, 2)
	end

	local value = transform(parent[key])

	if active(self, player) ~= profile then
		return false -- the transform yielded and the session ended meanwhile
	end
	local storable, problem = Storable.check(value)
	if not storable then
		error(`[NovaKit.DataService] Update {Path.toString(segments)}: {problem}`, 2)
	end
	local misfit = checkFits(parent, key, value, segments)
	if misfit then
		error(`[NovaKit.DataService] {misfit}`, 2)
	end

	parent[key] = value
	changed(self, player, profile.Data, segments)
	return true
end

local function getArray(self: Internal, player: Player, segments: Path.Segments): (Profile?, { any }?, string?)
	local profile = active(self, player)
	if profile == nil then
		return nil, nil, nil
	end
	local array = Path.get(profile.Data, segments)
	if type(array) ~= "table" then
		return profile,
			nil,
			`{Path.toString(segments)} is {if array == nil then "missing" else `a {type(array)}`}, not an array`
	end
	if not isArrayLike(array) then
		return profile, nil, `{Path.toString(segments)} is a dictionary, not an array`
	end
	return profile, array, nil
end

--[=[
	Inserts `value` into the array at `path` (at the end, or at `index`).
]=]
function DataService.Insert(self: Internal, player: Player, path: Path.Path, value: any, index: number?): boolean
	local segments = Path.parse(path)
	local reserved = checkWritable(segments)
	if reserved then
		error(`[NovaKit.DataService] {reserved}`, 2)
	end
	if value == nil then
		error("[NovaKit.DataService] Insert value must not be nil", 2)
	end
	local storable, problem = Storable.check(value)
	if not storable then
		error(`[NovaKit.DataService] Insert {Path.toString(segments)}: {problem}`, 2)
	end

	local profile, array, err = getArray(self, player, segments)
	if profile == nil then
		return false
	end
	if array == nil then
		error(`[NovaKit.DataService] {err}`, 2)
	end

	if index == nil then
		table.insert(array, value)
	else
		if type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > #array + 1 then
			error(`[NovaKit.DataService] Insert index {tostring(index)} is out of range 1..{#array + 1}`, 2)
		end
		table.insert(array, index, value)
	end
	changed(self, player, profile.Data, segments)
	return true
end

--[=[
	Removes and returns the element at `index` (default: the last one) of the array at `path`.
	Returns nil if the array is empty or the data isn't loaded.
]=]
function DataService.Remove(self: Internal, player: Player, path: Path.Path, index: number?): any
	local segments = Path.parse(path)
	local reserved = checkWritable(segments)
	if reserved then
		error(`[NovaKit.DataService] {reserved}`, 2)
	end

	local profile, array, err = getArray(self, player, segments)
	if profile == nil then
		return nil
	end
	if array == nil then
		error(`[NovaKit.DataService] {err}`, 2)
	end

	local length = #array
	if length == 0 then
		return nil
	end
	local position = index or length
	if type(position) ~= "number" or position % 1 ~= 0 or position < 1 or position > length then
		error(`[NovaKit.DataService] Remove index {tostring(index)} is out of range 1..{length}`, 2)
	end
	local removed = table.remove(array, position)
	changed(self, player, profile.Data, segments)
	return removed
end

--[=[
	Records `key` as claimed for this player and returns true, or returns false if it was
	claimed before (or the data isn't loaded). The record is saved with the rest of the data,
	so a reward guarded like this can't be granted twice, even across servers:

		if Data:ClaimOnce(player, "Code:LAUNCH") then
			Currency:Add(player, "Coins", 500, "Code")
		end

	Claims are kept forever; use them for genuinely one-time things (codes, quests, first-time
	rewards), not for per-event ids that grow without limit.
]=]
function DataService.ClaimOnce(self: Internal, player: Player, key: string): boolean
	if type(key) ~= "string" or key == "" or utf8.len(key) == nil then
		error("[NovaKit.DataService] ClaimOnce key must be a non-empty UTF-8 string", 2)
	end
	local profile = active(self, player)
	if profile == nil then
		return false
	end
	local data: any = profile.Data
	local claims = data[CLAIMS_KEY]
	if type(claims) ~= "table" then
		claims = {}
		data[CLAIMS_KEY] = claims
	end
	if claims[key] ~= nil then
		return false
	end
	claims[key] = os.time()
	return true
end

--[=[ True if `key` was claimed with ClaimOnce (false when not loaded). ]=]
function DataService.HasClaimed(self: Internal, player: Player, key: string): boolean
	local profile = active(self, player)
	if profile == nil then
		return false
	end
	local data: any = profile.Data
	local claims = data[CLAIMS_KEY]
	return type(claims) == "table" and claims[key] ~= nil
end

--[=[
	Calls `callback(player, value)` after any write through DataService that touches `path`:
	the path itself, a table above it, or something inside it. `value` is the current value
	at `path`. Writes made directly to the data table are not seen.
]=]
function DataService.OnChanged(
	self: Internal,
	path: Path.Path,
	callback: (player: Player, value: any) -> ()
): Connection
	local listener: Listener = {
		segments = Path.own(Path.parse(path)),
		callback = callback,
		connected = true,
	}
	table.insert(self._listeners, listener)
	return newConnection(function()
		listener.connected = false
		self._deadListeners += 1
		compactListeners(self)
	end)
end

--[=[
	Calls `callback(player, data)` for every player whose data is loaded, now and in the
	future. If the callback returns a function, it is called when that player's data unloads,
	before the final save, so it can still write. Neither should yield.

		Data:ObservePlayers(function(player, data)
			local trove = Trove.new()
			trove:Connect(player.CharacterAdded, onCharacter)
			return function()
				trove:Destroy()
			end
		end)
]=]
function DataService.ObservePlayers(self: Internal, callback: (player: Player, data: any) -> Cleanup?): Connection
	local observer: Observer = {
		callback = callback,
		cleanups = {},
		connected = true,
	}
	table.insert(self._observers, observer)
	for player, profile in self._profiles do
		if profile:IsActive() and not self._unloading[player] then
			task.spawn(runObserver, self, observer, player, profile)
		end
	end
	return newConnection(function()
		observer.connected = false
		local index = table.find(self._observers, observer)
		if index then
			table.remove(self._observers, index)
		end
		for player in observer.cleanups do
			runCleanup(observer, player)
		end
	end)
end

--[=[
	Stops handling players and ends every loaded session (they are saved). Mainly for tests.
]=]
function DataService.Destroy(self: Internal)
	if self._destroyed then
		return
	end
	self._destroyed = true
	self._trove:Destroy()
	for player, profile in table.clone(self._profiles) do
		self._leaving[player] = true
		unload(self, player, profile)
		profile:EndSession()
	end
	local replicator = self._replicator
	if replicator then
		replicator:Destroy()
		self._replicator = nil
	end
	self._loaded:Destroy()
end

return DataService
