--!strict
--[[
	LobbyService

	Physical party lobbies: players walk into a zone to join, the first one leads, and the
	party is teleported together into its own reserved server.

		local lobbies = LobbyService.new({ PlaceId = GAME_PLACE_ID })
		lobbies:Start()

	Default flow (every step is configurable, see Config)
	  1. A player walks into an empty lobby's zone and becomes its leader. The 18 second
	     countdown starts.
	  2. The leader picks a party size between 1 and 6 and confirms it (LobbyClient.Confirm).
	     Until then nobody else can join.
	  3. Others walk in until the party is full. A full, confirmed party leaves early (after
	     FullDepartureDelay seconds), otherwise it leaves when the countdown ends.
	  4. Members can leave (LobbyClient.Leave), walk out, die or disconnect. If the leader
	     goes, the longest-waiting member takes over. A lobby that empties resets.
	  5. On departure everyone is teleported into one new reserved server. If that fails they
	     are moved to the lobby's Exit and told why; anyone whose own teleport fails later is
	     handled the same way.

	Setting up a lobby in Studio
	  Tag a Model "NovaLobby" (or the Tag you configure) containing:
	    Zone   (BasePart, required)  invisible, CanCollide off, tall enough to hold a character
	    Inside (BasePart, optional)  joining players are moved on top of it
	    Exit   (BasePart, optional)  leaving / rejected / failed players are moved on top of it
	  or tag the zone part itself. Optional attributes on the tagged instance override the
	  config for that lobby: LobbyId (string), PlaceId, MinCapacity, MaxCapacity, Countdown.

	  If Inside is outside the Zone (a separate waiting room), set LeaveWhenOutsideZone = false,
	  otherwise players would leave the moment they are moved there.

	A player who leaves (or can't join) must step out of the zone before it takes them again,
	so standing on a pad after pressing Leave doesn't rejoin them.

	Teleport data sent to the game server (read it there with Session):
	  { NovaCoopParty = { Id, LobbyId, ServerId, Leader = userId, Members = { userId }, Capacity },
	    Custom = <what Config.TeleportData returned> }
]]

local CollectionService = game:GetService("CollectionService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage.NovaKit
local Net = require(NovaKit.Net)
local Signal = require(NovaKit.Packages.Signal)
local World = require(ReplicatedStorage.NovaCoop.World)

local SharedState = require(script.Parent.SharedState)
local Teleport = require(script.Parent.Teleport)

export type LobbyState = "Idle" | "Configuring" | "Open" | "Departing"

export type Lobby = {
	-- Read these, don't write them: change lobbies through LobbyService methods.
	Id: string,
	Instance: Instance,
	Zone: BasePart,
	Inside: Instance?,
	Exit: Instance?,
	PlaceId: number,
	MinCapacity: number,
	MaxCapacity: number,
	Countdown: number,
	State: LobbyState,
	Leader: Player?,
	Members: { Player }, -- in the order they joined
	Capacity: number?, -- the confirmed party size
	DepartAt: number?, -- workspace:GetServerTimeNow() time of departure
	_countdownEnds: number?,
	_fullSince: number?,
}

export type Party = {
	Id: string,
	LobbyId: string,
	PlaceId: number,
	ServerId: string, -- the reserved server's id (TeleportOptions.ReservedServerId)
	Leader: Player,
	Members: { Player },
	Capacity: number,
}

export type Config = {
	PlaceId: number?, -- destination place; required unless every lobby has a PlaceId attribute
	Tag: string?, -- CollectionService tag marking lobbies (default "NovaLobby")
	MinCapacity: number?, -- smallest party size the leader may pick (default 1)
	MaxCapacity: number?, -- largest party size (default 6)
	RequireConfirmation: boolean?, -- leader confirms a size before others join (default true);
	-- when false the lobby opens at once with MaxCapacity
	Countdown: number?, -- seconds from CountdownStart to departure (default 18)
	CountdownStart: ("FirstPlayer" | "Confirmed")?, -- default "FirstPlayer"
	FullDepartureDelay: number?, -- seconds left once a confirmed party is full (default 3, 0 = at once)
	AllowLeaderStart: boolean?, -- the leader may depart early with whoever is there (default false)
	LeaveWhenOutsideZone: boolean?, -- members who walk out of the zone leave (default true)
	EjectRejected: boolean?, -- move players who can't join to the Exit (default false)
	PollInterval: number?, -- seconds between zone checks (default 0.2)
	CanJoin: ((player: Player, lobby: Lobby) -> (boolean, string?))?, -- extra join rule; return
	-- false and a reason to refuse (the player is told the reason and must step out to retry)
	TeleportData: ((party: Party) -> { [string]: any }?)?, -- extra data for the game server
}

type Settings = {
	PlaceId: number?,
	Tag: string,
	MinCapacity: number,
	MaxCapacity: number,
	RequireConfirmation: boolean,
	Countdown: number,
	CountdownStart: string,
	FullDepartureDelay: number,
	AllowLeaderStart: boolean,
	LeaveWhenOutsideZone: boolean,
	EjectRejected: boolean,
	PollInterval: number,
	CanJoin: ((Player, Lobby) -> (boolean, string?))?,
	TeleportData: ((Party) -> { [string]: any }?)?,
}

type Rejection = { lobby: Lobby, reason: string }

local COMMAND_REMOTE = "NovaCoopLobby"
local NOTICE_REMOTE = "NovaCoopLobbyNotice"
local CHANNEL = "NovaCoopLobby"
local COMMANDS = { "Leave", "Confirm", "Start", "Transfer" }

-- Join refusals that clear up by themselves; the zone keeps trying these players.
local TRANSIENT: { [string]: boolean } = { Configuring = true, Full = true, Departing = true }

local LobbyService = {}
LobbyService.__index = LobbyService

type Fields = {
	PlayerJoined: Signal.Signal<Lobby, Player>,
	PlayerLeft: Signal.Signal<Lobby, Player, string>,
	LeaderChanged: Signal.Signal<Lobby, Player?>,
	StateChanged: Signal.Signal<Lobby, LobbyState>,
	PartyDeparting: Signal.Signal<Lobby, Party>,
	PartyDeparted: Signal.Signal<Lobby, Party, Teleport.Result>,
	DepartureFailed: Signal.Signal<Lobby, Party, string>,

	_settings: Settings,
	_lobbies: { [string]: Lobby },
	_byInstance: { [Instance]: Lobby },
	_memberOf: { [Player]: Lobby },
	_blocked: { [Player]: Lobby },
	_rejected: { [Player]: Rejection },
	_departed: { [Player]: Lobby },
	_shared: SharedState.SharedState?,
	_connections: { RBXScriptConnection },
	_teleportFailed: Signal.Connection?,
	_elapsed: number,
	_started: boolean,
	_destroyed: boolean,
}

export type LobbyService = typeof(setmetatable({} :: Fields, LobbyService))

local active: LobbyService? = nil

local function now(): number
	return Workspace:GetServerTimeNow()
end

local function isWholeNumber(value: any): boolean
	return type(value) == "number" and value == value and value % 1 == 0 and value > 0 and value < math.huge
end

local function resolve(config: Config): Settings
	assert(type(config) == "table", "[NovaCoop.LobbyService] config table expected")
	local settings: Settings = {
		PlaceId = config.PlaceId,
		Tag = config.Tag or "NovaLobby",
		MinCapacity = config.MinCapacity or 1,
		MaxCapacity = config.MaxCapacity or 6,
		RequireConfirmation = config.RequireConfirmation ~= false,
		Countdown = config.Countdown or 18,
		CountdownStart = config.CountdownStart or "FirstPlayer",
		FullDepartureDelay = config.FullDepartureDelay or 3,
		AllowLeaderStart = config.AllowLeaderStart == true,
		LeaveWhenOutsideZone = config.LeaveWhenOutsideZone ~= false,
		EjectRejected = config.EjectRejected == true,
		PollInterval = config.PollInterval or 0.2,
		CanJoin = config.CanJoin,
		TeleportData = config.TeleportData,
	}
	assert(
		settings.PlaceId == nil or isWholeNumber(settings.PlaceId),
		"[NovaCoop.LobbyService] PlaceId must be a place id"
	)
	assert(isWholeNumber(settings.MinCapacity), "[NovaCoop.LobbyService] MinCapacity must be a whole number >= 1")
	assert(
		isWholeNumber(settings.MaxCapacity) and settings.MaxCapacity >= settings.MinCapacity,
		"[NovaCoop.LobbyService] MaxCapacity must be a whole number >= MinCapacity"
	)
	assert(settings.Countdown > 0, "[NovaCoop.LobbyService] Countdown must be positive")
	assert(
		settings.CountdownStart == "FirstPlayer" or settings.CountdownStart == "Confirmed",
		'[NovaCoop.LobbyService] CountdownStart must be "FirstPlayer" or "Confirmed"'
	)
	assert(settings.FullDepartureDelay >= 0, "[NovaCoop.LobbyService] FullDepartureDelay must be >= 0")
	assert(settings.PollInterval > 0, "[NovaCoop.LobbyService] PollInterval must be positive")
	return settings
end

local function numberAttribute(instance: Instance, name: string, fallback: number?): number?
	local value = instance:GetAttribute(name)
	if value == nil then
		return fallback
	end
	if not isWholeNumber(value) then
		warn(`[NovaCoop.LobbyService] {instance:GetFullName()} attribute {name} must be a whole number; ignored`)
		return fallback
	end
	return value :: number
end

local function findPoint(instance: Instance, name: string): Instance?
	local child = instance:FindFirstChild(name)
	if child and (child:IsA("BasePart") or child:IsA("Attachment")) then
		return child
	end
	return nil
end

-- Replication ------------------------------------------------------------------------------

local function snapshot(lobby: Lobby): { [string]: any }
	local members = table.create(#lobby.Members)
	for index, member in lobby.Members do
		members[index] = member.UserId
	end
	local leader = lobby.Leader
	return {
		Id = lobby.Id,
		State = lobby.State,
		Leader = if leader then leader.UserId else nil,
		Members = members,
		Capacity = lobby.Capacity,
		MinCapacity = lobby.MinCapacity,
		MaxCapacity = lobby.MaxCapacity,
		DepartAt = lobby.DepartAt,
	}
end

local function publish(self: LobbyService, lobby: Lobby)
	local shared = self._shared
	if shared and self._lobbies[lobby.Id] == lobby then
		shared.State.Lobbies[lobby.Id] = snapshot(lobby)
		shared:Changed({ "Lobbies", lobby.Id })
	end
end

local function notify(player: Player, kind: string, detail: string?)
	if player.Parent == Players then
		Net.Event(NOTICE_REMOTE):FireClient(player, kind, detail)
	end
end

-- Lobby state --------------------------------------------------------------------------------

local function setState(self: LobbyService, lobby: Lobby, state: LobbyState)
	if lobby.State ~= state then
		lobby.State = state
		self.StateChanged:Fire(lobby, state)
	end
end

local function setLeader(self: LobbyService, lobby: Lobby, leader: Player?)
	if lobby.Leader ~= leader then
		lobby.Leader = leader
		self.LeaderChanged:Fire(lobby, leader)
	end
end

-- Recomputes DepartAt from the countdown and, for a full confirmed party, the early departure.
local function refreshCountdown(self: LobbyService, lobby: Lobby)
	local capacity = lobby.Capacity
	local full = lobby.State == "Open" and capacity ~= nil and #lobby.Members >= capacity
	if full then
		lobby._fullSince = lobby._fullSince or now()
	else
		lobby._fullSince = nil
	end
	local departAt = lobby._countdownEnds
	local fullSince = lobby._fullSince
	if fullSince then
		local early = fullSince + self._settings.FullDepartureDelay
		departAt = if departAt then math.min(departAt, early) else early
	end
	lobby.DepartAt = departAt
end

local function clearLobby(self: LobbyService, lobby: Lobby)
	for _, member in lobby.Members do
		if self._memberOf[member] == lobby then
			self._memberOf[member] = nil
		end
	end
	table.clear(lobby.Members)
	lobby.Capacity = nil
	lobby._countdownEnds = nil
	lobby._fullSince = nil
	lobby.DepartAt = nil
	setLeader(self, lobby, nil)
	setState(self, lobby, "Idle")
end

-- Moves `player` out (to the Exit if there is one) and makes them step out before rejoining.
local function release(self: LobbyService, player: Player, lobby: Lobby, moveToExit: boolean)
	if player.Parent ~= Players then
		return
	end
	self._blocked[player] = lobby
	self._rejected[player] = nil
	local exit = lobby.Exit
	if moveToExit and exit then
		World.placeCharacter(player, exit, true)
	end
end

local function join(self: LobbyService, player: Player, lobby: Lobby): (boolean, string?)
	if self._memberOf[player] then
		return false, "AlreadyInLobby"
	elseif Teleport.IsTeleporting(player) then
		return false, "Teleporting"
	elseif lobby.State == "Departing" then
		return false, "Departing"
	elseif lobby.State == "Configuring" then
		return false, "Configuring"
	end
	local capacity = lobby.Capacity
	if lobby.State == "Open" and capacity and #lobby.Members >= capacity then
		return false, "Full"
	end
	local canJoin = self._settings.CanJoin
	if canJoin then
		local ok, allowed, reason = xpcall(canJoin, debug.traceback, player, lobby)
		if not ok then
			warn(`[NovaCoop.LobbyService] CanJoin errored: {allowed}`)
			return false, "Denied"
		elseif not allowed then
			return false, if type(reason) == "string" then reason else "Denied"
		end
	end

	table.insert(lobby.Members, player)
	self._memberOf[player] = lobby
	self._blocked[player] = nil
	self._rejected[player] = nil
	if lobby.State == "Idle" then
		local settings = self._settings
		if settings.RequireConfirmation then
			setState(self, lobby, "Configuring")
		else
			lobby.Capacity = lobby.MaxCapacity
			setState(self, lobby, "Open")
		end
		if settings.CountdownStart == "FirstPlayer" or not settings.RequireConfirmation then
			lobby._countdownEnds = now() + lobby.Countdown
		end
		setLeader(self, lobby, player)
	end
	refreshCountdown(self, lobby)
	local inside = lobby.Inside
	if inside then
		World.placeCharacter(player, inside, true)
	end
	publish(self, lobby)
	self.PlayerJoined:Fire(lobby, player)
	return true, nil
end

local function leave(self: LobbyService, player: Player, reason: string): boolean
	local lobby = self._memberOf[player]
	if lobby == nil then
		return false
	end
	if lobby.State == "Departing" and reason ~= "Disconnected" then
		return false -- the teleport is already under way
	end
	local index = table.find(lobby.Members, player)
	if index then
		table.remove(lobby.Members, index)
	end
	self._memberOf[player] = nil
	if reason ~= "Disconnected" then
		release(self, player, lobby, reason ~= "Died")
		notify(player, "Left", reason)
	end
	if lobby.State ~= "Departing" then
		if #lobby.Members == 0 then
			clearLobby(self, lobby)
		else
			if lobby.Leader == player then
				setLeader(self, lobby, lobby.Members[1])
			end
			refreshCountdown(self, lobby)
		end
	end
	publish(self, lobby)
	self.PlayerLeft:Fire(lobby, player, reason)
	return true
end

local function encodeParty(party: Party): { [string]: any }
	local members = table.create(#party.Members)
	for index, member in party.Members do
		members[index] = member.UserId
	end
	return {
		Id = party.Id,
		LobbyId = party.LobbyId,
		ServerId = party.ServerId,
		Leader = party.Leader.UserId,
		Members = members,
		Capacity = party.Capacity,
	}
end

local function depart(self: LobbyService, lobby: Lobby)
	if lobby.State == "Departing" or self._lobbies[lobby.Id] ~= lobby then
		return
	end
	local members = {}
	for _, member in lobby.Members do
		if member.Parent == Players then
			table.insert(members, member)
		end
	end
	if #members == 0 then
		clearLobby(self, lobby)
		publish(self, lobby)
		return
	end

	local party: Party = {
		Id = HttpService:GenerateGUID(false),
		LobbyId = lobby.Id,
		PlaceId = lobby.PlaceId,
		ServerId = HttpService:GenerateGUID(false),
		Leader = if lobby.Leader and table.find(members, lobby.Leader) then lobby.Leader else members[1],
		Members = members,
		Capacity = lobby.Capacity or #members,
	}
	lobby._countdownEnds = nil
	lobby._fullSince = nil
	lobby.DepartAt = nil
	setState(self, lobby, "Departing")
	publish(self, lobby)
	for _, member in members do
		notify(member, "Departing", party.Id)
	end
	self.PartyDeparting:Fire(lobby, party)

	task.spawn(function()
		local data: { [string]: any } = { NovaCoopParty = encodeParty(party) }
		local custom = self._settings.TeleportData
		if custom then
			local ok, extra = xpcall(custom, debug.traceback, party)
			if ok then
				data.Custom = extra
			else
				warn(`[NovaCoop.LobbyService] TeleportData errored: {extra}`)
			end
		end

		local result = Teleport.ToReservedServer(party.PlaceId, members, { Data = data, ServerId = party.ServerId })
		if self._destroyed then
			return
		end
		clearLobby(self, lobby)
		publish(self, lobby)

		for _, member in members do
			if member.Parent ~= Players then
				continue
			end
			local started = result.Success and table.find(result.Players, member) ~= nil
			if started and not result.Simulated then
				self._departed[member] = lobby
			elseif started then
				release(self, member, lobby, true)
				notify(member, "Simulated", "Teleports don't work in Studio; the party would have left now")
			else
				release(self, member, lobby, true)
				notify(member, "TeleportFailed", result.Error or "Teleport failed")
			end
		end
		if result.Success then
			self.PartyDeparted:Fire(lobby, party, result)
		else
			self.DepartureFailed:Fire(lobby, party, result.Error or "Teleport failed")
		end
	end)
end

local function lobbyAt(self: LobbyService, position: Vector3): Lobby?
	for _, lobby in self._lobbies do
		if World.isInside(lobby.Zone, position) then
			return lobby
		end
	end
	return nil
end

local function tryJoin(self: LobbyService, player: Player, lobby: Lobby)
	local ok, reason = join(self, player, lobby)
	if ok then
		return
	end
	local why = reason or "Denied"
	local previous = self._rejected[player]
	if previous == nil or previous.lobby ~= lobby or previous.reason ~= why then
		self._rejected[player] = { lobby = lobby, reason = why }
		notify(player, "Rejected", why)
	end
	if not TRANSIENT[why] then
		self._blocked[player] = lobby
	end
	local exit = lobby.Exit
	if self._settings.EjectRejected and exit then
		self._rejected[player] = nil
		World.placeCharacter(player, exit, true)
	end
end

local function poll(self: LobbyService)
	local settings = self._settings
	for _, player in Players:GetPlayers() do
		if Teleport.IsTeleporting(player) then
			continue
		end
		local root = World.rootPart(player)
		local lobby = self._memberOf[player]
		if lobby then
			if lobby.State ~= "Departing" then
				if root == nil then
					leave(self, player, "Died")
				elseif settings.LeaveWhenOutsideZone and not World.isInside(lobby.Zone, root.Position) then
					leave(self, player, "LeftZone")
				end
			end
		elseif root then
			local position = root.Position
			local blocked: Lobby? = self._blocked[player]
			if blocked and (self._lobbies[blocked.Id] ~= blocked or not World.isInside(blocked.Zone, position)) then
				self._blocked[player] = nil
				blocked = nil
			end
			local target = lobbyAt(self, position)
			if target == nil then
				self._rejected[player] = nil
			elseif target ~= blocked then
				tryJoin(self, player, target)
			end
		end
	end

	local time = now()
	for _, lobby in self._lobbies do
		local departAt = lobby.DepartAt
		if lobby.State ~= "Departing" and departAt and time >= departAt then
			depart(self, lobby)
		end
	end
end

local function onCommand(self: LobbyService, player: Player, command: string, argument: number?)
	if command == "Leave" then
		self:Leave(player)
	elseif command == "Confirm" and argument then
		self:Confirm(player, argument)
	elseif command == "Start" then
		local lobby = self._memberOf[player]
		if lobby and lobby.Leader == player and self._settings.AllowLeaderStart then
			depart(self, lobby)
		end
	elseif command == "Transfer" and argument then
		local target = Players:GetPlayerByUserId(argument)
		if target then
			self:TransferLeader(player, target)
		end
	end
end

-- Public API -------------------------------------------------------------------------------

--[=[
	Creates the service. Call Start to begin. Only one LobbyService can be started at a time.
]=]
function LobbyService.new(config: Config): LobbyService
	local self = setmetatable(
		{
			PlayerJoined = Signal.new(),
			PlayerLeft = Signal.new(),
			LeaderChanged = Signal.new(),
			StateChanged = Signal.new(),
			PartyDeparting = Signal.new(),
			PartyDeparted = Signal.new(),
			DepartureFailed = Signal.new(),

			_settings = resolve(config),
			_lobbies = {},
			_byInstance = {},
			_memberOf = {},
			_blocked = {},
			_rejected = {},
			_departed = {},
			_shared = nil,
			_connections = {},
			_teleportFailed = nil,
			_elapsed = 0,
			_started = false,
			_destroyed = false,
		} :: Fields,
		LobbyService
	)
	return self
end

--[=[
	Finds tagged lobbies (now and later), starts the zone checks and accepts client commands.
]=]
function LobbyService.Start(self: LobbyService)
	if self._started or self._destroyed then
		return
	end
	assert(active == nil, "[NovaCoop.LobbyService] another LobbyService is already running")
	active = self
	self._started = true
	Net.Event(NOTICE_REMOTE) -- exists before any client waits for it
	self._shared = SharedState.new(CHANNEL, { Lobbies = {} }, { Everyone = true })

	local connections = self._connections
	local tag = self._settings.Tag
	for _, instance in CollectionService:GetTagged(tag) do
		self:AddLobby(instance)
	end
	table.insert(
		connections,
		CollectionService:GetInstanceAddedSignal(tag):Connect(function(instance: Instance)
			self:AddLobby(instance)
		end)
	)
	table.insert(
		connections,
		CollectionService:GetInstanceRemovedSignal(tag):Connect(function(instance: Instance)
			self:RemoveLobby(instance)
		end)
	)
	table.insert(
		connections,
		RunService.Heartbeat:Connect(function(deltaTime: number)
			self._elapsed += deltaTime
			if self._elapsed >= self._settings.PollInterval then
				self._elapsed = 0
				poll(self)
			end
		end)
	)
	table.insert(
		connections,
		Players.PlayerRemoving:Connect(function(player: Player)
			leave(self, player, "Disconnected")
			self._blocked[player] = nil
			self._rejected[player] = nil
			self._departed[player] = nil
		end)
	)
	self._teleportFailed = Teleport.Failed:Connect(function(player: Player, reason: string, message: string)
		local lobby = self._departed[player]
		if lobby then
			self._departed[player] = nil
			release(self, player, lobby, true)
			notify(player, "TeleportFailed", `{reason}: {message}`)
		end
	end)
	table.insert(
		connections,
		Net.OnServerEvent(
			COMMAND_REMOTE,
			{ Net.OneOf(COMMANDS), Net.Optional(Net.Integer(1)) },
			function(player, command, argument)
				onCommand(self, player, command, argument)
			end,
			{ RateLimit = 4, Burst = 8 }
		)
	)
end

--[=[
	Registers `instance` as a lobby (tagged instances are added automatically). Returns the
	lobby, or nil if it has no zone or no destination place.
]=]
function LobbyService.AddLobby(self: LobbyService, instance: Instance): Lobby?
	local existing = self._byInstance[instance]
	if existing then
		return existing
	end
	local zone: BasePart? = nil
	if instance:IsA("BasePart") then
		zone = instance
	else
		local child = instance:FindFirstChild("Zone")
		if child and child:IsA("BasePart") then
			zone = child
		end
	end
	if zone == nil then
		warn(`[NovaCoop.LobbyService] {instance:GetFullName()} has no Zone part; not a lobby`)
		return nil
	end
	local settings = self._settings
	local placeId = numberAttribute(instance, "PlaceId", settings.PlaceId)
	if placeId == nil then
		warn(`[NovaCoop.LobbyService] {instance:GetFullName()} has no PlaceId (config or attribute); not a lobby`)
		return nil
	end
	local minCapacity = numberAttribute(instance, "MinCapacity", settings.MinCapacity) :: number
	local maxCapacity = numberAttribute(instance, "MaxCapacity", settings.MaxCapacity) :: number
	if maxCapacity < minCapacity then
		warn(`[NovaCoop.LobbyService] {instance:GetFullName()} MaxCapacity < MinCapacity; using the config values`)
		minCapacity, maxCapacity = settings.MinCapacity, settings.MaxCapacity
	end

	local idAttribute = instance:GetAttribute("LobbyId")
	local baseId = if type(idAttribute) == "string" and idAttribute ~= "" then idAttribute else instance.Name
	local id = baseId
	local suffix = 1
	while self._lobbies[id] do
		suffix += 1
		id = `{baseId}_{suffix}`
	end
	if id ~= baseId then
		warn(`[NovaCoop.LobbyService] lobby id "{baseId}" is taken; using "{id}" (set a LobbyId attribute)`)
	end

	local container: Instance = if instance:IsA("BasePart") then (instance.Parent or instance) else instance
	local lobby: Lobby = {
		Id = id,
		Instance = instance,
		Zone = zone,
		Inside = findPoint(container, "Inside"),
		Exit = findPoint(container, "Exit"),
		PlaceId = placeId,
		MinCapacity = minCapacity,
		MaxCapacity = maxCapacity,
		Countdown = numberAttribute(instance, "Countdown", settings.Countdown) :: number,
		State = "Idle",
		Leader = nil,
		Members = {},
		Capacity = nil,
		DepartAt = nil,
		_countdownEnds = nil,
		_fullSince = nil,
	}
	self._lobbies[id] = lobby
	self._byInstance[instance] = lobby
	publish(self, lobby)
	return lobby
end

--[=[
	Removes a lobby. Its members are told it closed ("Left", "Closed").
]=]
function LobbyService.RemoveLobby(self: LobbyService, instance: Instance)
	local lobby = self._byInstance[instance]
	if lobby == nil then
		return
	end
	for _, member in table.clone(lobby.Members) do
		if self._memberOf[member] == lobby then
			self._memberOf[member] = nil
			notify(member, "Left", "Closed")
			self.PlayerLeft:Fire(lobby, member, "Closed")
		end
	end
	for player, blocked in self._blocked do
		if blocked == lobby then
			self._blocked[player] = nil
		end
	end
	table.clear(lobby.Members)
	self._byInstance[instance] = nil
	self._lobbies[lobby.Id] = nil
	local shared = self._shared
	if shared then
		shared.State.Lobbies[lobby.Id] = nil
		shared:Changed({ "Lobbies", lobby.Id })
	end
end

function LobbyService.GetLobby(self: LobbyService, id: string): Lobby?
	return self._lobbies[id]
end

function LobbyService.GetLobbies(self: LobbyService): { Lobby }
	local list = {}
	for _, lobby in self._lobbies do
		table.insert(list, lobby)
	end
	return list
end

function LobbyService.GetLobbyOf(self: LobbyService, player: Player): Lobby?
	return self._memberOf[player]
end

--[=[
	Adds `player` to a lobby without walking in (for a "Play" button or matchmaking). Same
	rules as walking in. If LeaveWhenOutsideZone is on, the lobby needs an Inside point within
	the zone or the player leaves at the next check.
]=]
function LobbyService.Join(self: LobbyService, player: Player, lobbyId: string): (boolean, string?)
	local lobby = self._lobbies[lobbyId]
	if lobby == nil then
		return false, "NoSuchLobby"
	end
	return join(self, player, lobby)
end

--[=[ Removes `player` from their lobby. False if they are in none or it is departing. ]=]
function LobbyService.Leave(self: LobbyService, player: Player): boolean
	return leave(self, player, "Requested")
end

--[=[
	The leader confirms the party size; the lobby opens to other players.
]=]
function LobbyService.Confirm(self: LobbyService, player: Player, capacity: number): boolean
	local lobby = self._memberOf[player]
	if lobby == nil or lobby.Leader ~= player or lobby.State ~= "Configuring" then
		return false
	end
	if not isWholeNumber(capacity) or capacity < lobby.MinCapacity or capacity > lobby.MaxCapacity then
		return false
	end
	if capacity < #lobby.Members then
		return false
	end
	lobby.Capacity = capacity
	if self._settings.CountdownStart == "Confirmed" then
		lobby._countdownEnds = now() + lobby.Countdown
	end
	setState(self, lobby, "Open")
	refreshCountdown(self, lobby)
	publish(self, lobby)
	return true
end

--[=[ The leader hands leadership to another member. ]=]
function LobbyService.TransferLeader(self: LobbyService, player: Player, target: Player): boolean
	local lobby = self._memberOf[player]
	if lobby == nil or lobby.Leader ~= player or target == player or self._memberOf[target] ~= lobby then
		return false
	end
	if lobby.State == "Departing" then
		return false
	end
	setLeader(self, lobby, target)
	publish(self, lobby)
	return true
end

--[=[ Sends a lobby's party now, whatever the countdown says. ]=]
function LobbyService.Depart(self: LobbyService, lobbyId: string): boolean
	local lobby = self._lobbies[lobbyId]
	if lobby == nil or lobby.State == "Departing" or #lobby.Members == 0 then
		return false
	end
	depart(self, lobby)
	return true
end

function LobbyService.Destroy(self: LobbyService)
	if self._destroyed then
		return
	end
	self._destroyed = true
	for _, connection in self._connections do
		connection:Disconnect()
	end
	table.clear(self._connections)
	local teleportFailed = self._teleportFailed
	if teleportFailed then
		teleportFailed:Disconnect()
	end
	local shared = self._shared
	if shared then
		shared:Destroy()
		self._shared = nil
	end
	if active == self then
		active = nil
	end
	for _, signal in
		{
			self.PlayerJoined,
			self.PlayerLeft,
			self.LeaderChanged,
			self.StateChanged,
			self.PartyDeparting,
			self.PartyDeparted,
			self.DepartureFailed,
		} :: { any }
	do
		signal:Destroy()
	end
end

return LobbyService
