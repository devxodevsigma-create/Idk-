--!strict
--[[
	Session

	The game-server side of a party: who belongs to the run, when it begins, how it ends, and
	what happens next (play again or go back to the lobby). One Session per server.

		local session = Session.new({ LobbyPlaceId = LOBBY_PLACE_ID })
		session.Began:Connect(function(round)
			-- set up the run (round 1, then 2, 3... after each replay)
		end)
		session:Start()
		...
		session:Complete({ Ending = "Warm" })

	Lifecycle
	  Waiting    the party is arriving. The session begins once everyone the lobby sent is
	             here, or ArrivalTimeout seconds after the first arrival with whoever made it.
	             Without party data (Studio, or a direct join) it waits for TestPartySize players.
	  Running    the run is on; call Complete(result) or Fail(reason) to end it.
	  Completed  / Failed: the run is over. Players vote to replay (ReplayRule decides
	             whose votes count) or go back to the lobby, alone or all together.
	  A replay begins a new round: Began fires again and the state is Running.

	Members
	  Everyone in the server is a member: in a reserved server only teleported players can
	  arrive. Party members who haven't arrived are "Expected", players here are "Present",
	  players who disconnected are "Left" (and Present again if they come back). The leader is
	  the party's leader while present, otherwise the longest-present member.

	Party data comes from the lobby (LobbyService) through teleport data, which passes through
	the client: it is validated, and only trusted for who to wait for and who leads.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage.NovaKit
local Net = require(NovaKit.Net)
local Signal = require(NovaKit.Packages.Signal)

local SharedState = require(script.Parent.SharedState)
local Teleport = require(script.Parent.Teleport)

export type SessionState = "Waiting" | "Running" | "Completed" | "Failed"
export type MemberStatus = "Expected" | "Present" | "Left"

export type Party = {
	Id: string,
	LobbyId: string?,
	ServerId: string?,
	Leader: number?, -- user id
	Members: { number }, -- user ids
	Capacity: number?,
	Custom: { [string]: any }?, -- what the lobby's TeleportData hook returned
}

export type Member = {
	UserId: number,
	Player: Player?,
	Status: MemberStatus,
	Order: number, -- when they first arrived (or were expected); lower is earlier
}

export type Config = {
	LobbyPlaceId: number?, -- where ReturnToLobby sends players (needed outside Studio)
	AcceptPartyFrom: { number }?, -- only read party data from teleports started in these places
	ArrivalTimeout: number?, -- seconds after the first arrival to wait for the rest (default 30)
	TestPartySize: number?, -- players to wait for when there is no party data (default 1)
	AutoBegin: boolean?, -- begin when the party is here (default true); false: call Begin yourself
	ReplayRule: ("Leader" | "Everyone")?, -- whose replay vote starts a replay (default "Leader")
	AutoReturnAfter: number?, -- seconds after a run ends before everyone is sent back (default: never)
	KickOnReturnFailure: boolean?, -- kick players who can't be sent back (default true)
	ReturnData: ((session: Session) -> { [string]: any }?)?, -- extra teleport data for the lobby
}

type Settings = {
	LobbyPlaceId: number?,
	AcceptPartyFrom: { number }?,
	ArrivalTimeout: number,
	TestPartySize: number,
	AutoBegin: boolean,
	ReplayRule: string,
	AutoReturnAfter: number?,
	KickOnReturnFailure: boolean,
	ReturnData: ((Session) -> { [string]: any }?)?,
}

type Observer = {
	callback: (Player) -> (() -> ())?,
	cleanups: { [Player]: () -> () },
	connected: boolean,
}

export type Connection = { Connected: boolean, Disconnect: (self: Connection) -> () }

local COMMAND_REMOTE = "NovaCoopSession"
local NOTICE_REMOTE = "NovaCoopSessionNotice"
local CHANNEL = "NovaCoopSession"
local RETURN_KICK = "We couldn't take you back to the lobby. Please rejoin the game."

local Session = {}
Session.__index = Session

type Fields = {
	State: SessionState,
	Round: number,

	MemberAdded: Signal.Signal<Player>,
	MemberRemoved: Signal.Signal<Player>,
	LeaderChanged: Signal.Signal<Player?>,
	StateChanged: Signal.Signal<SessionState, SessionState>,
	Began: Signal.Signal<number>,
	Ended: Signal.Signal<SessionState, { [string]: any }?>,

	_settings: Settings,
	_party: Party?,
	_members: { [number]: Member },
	_order: number,
	_leader: Player?,
	_result: { [string]: any }?,
	_votes: { [number]: boolean },
	_returning: { [Player]: boolean },
	_observers: { Observer },
	_shared: SharedState.SharedState?,
	_connections: { RBXScriptConnection },
	_teleportFailed: Signal.Connection?,
	_arrivalTimer: thread?,
	_returnTimer: thread?,
	_started: boolean,
	_destroyed: boolean,
}

export type Session = typeof(setmetatable({} :: Fields, Session))

local active: Session? = nil

local function now(): number
	return Workspace:GetServerTimeNow()
end

local function cancel(thread: thread?)
	if thread and coroutine.status(thread) == "suspended" then
		task.cancel(thread)
	end
end

local function isUserId(value: any): boolean
	return type(value) == "number" and value == value and value % 1 == 0 and value > 0 and value < 2 ^ 53
end

local function shortString(value: any): string?
	return if type(value) == "string" and #value <= 100 and utf8.len(value) ~= nil then value else nil
end

-- Teleport data is untrusted: keep only well-formed fields.
local function readParty(data: { [string]: any }?): Party?
	if data == nil then
		return nil
	end
	local raw = data.NovaCoopParty
	if type(raw) ~= "table" then
		return nil
	end
	local id = shortString(raw.Id)
	if id == nil then
		return nil
	end
	local members = {}
	if type(raw.Members) == "table" then
		for _, userId in raw.Members do
			if isUserId(userId) and table.find(members, userId) == nil and #members < 100 then
				table.insert(members, userId)
			end
		end
	end
	return {
		Id = id,
		LobbyId = shortString(raw.LobbyId),
		ServerId = shortString(raw.ServerId),
		Leader = if isUserId(raw.Leader) then raw.Leader else nil,
		Members = members,
		Capacity = if isUserId(raw.Capacity) then raw.Capacity else nil,
		Custom = if type(data.Custom) == "table" then data.Custom else nil,
	}
end

local function resolve(config: Config?): Settings
	local given: Config = config or {}
	local settings: Settings = {
		LobbyPlaceId = given.LobbyPlaceId,
		AcceptPartyFrom = given.AcceptPartyFrom,
		ArrivalTimeout = given.ArrivalTimeout or 30,
		TestPartySize = given.TestPartySize or 1,
		AutoBegin = given.AutoBegin ~= false,
		ReplayRule = given.ReplayRule or "Leader",
		AutoReturnAfter = given.AutoReturnAfter,
		KickOnReturnFailure = given.KickOnReturnFailure ~= false,
		ReturnData = given.ReturnData,
	}
	assert(settings.ArrivalTimeout >= 0, "[NovaCoop.Session] ArrivalTimeout must be >= 0")
	assert(settings.TestPartySize >= 1, "[NovaCoop.Session] TestPartySize must be at least 1")
	assert(
		settings.ReplayRule == "Leader" or settings.ReplayRule == "Everyone",
		'[NovaCoop.Session] ReplayRule must be "Leader" or "Everyone"'
	)
	return settings
end

-- Replication ------------------------------------------------------------------------------

local function setShared(self: Session, key: string, value: any)
	local shared = self._shared
	if shared then
		shared.State[key] = value
		shared:Changed(key)
	end
end

local function publishMember(self: Session, member: Member)
	local shared = self._shared
	if shared then
		local key = tostring(member.UserId)
		local player = member.Player
		shared.State.Members[key] = {
			UserId = member.UserId,
			Name = if player then player.DisplayName else nil,
			Status = member.Status,
			Order = member.Order,
		}
		shared:Changed({ "Members", key })
	end
end

local function publishVotes(self: Session)
	local votes = {}
	for userId in self._votes do
		votes[tostring(userId)] = true
	end
	setShared(self, "ReplayVotes", votes)
end

local function notify(player: Player, kind: string, detail: string?)
	if player.Parent == Players then
		Net.Event(NOTICE_REMOTE):FireClient(player, kind, detail)
	end
end

-- Members --------------------------------------------------------------------------------------

local function presentMembers(self: Session): { Member }
	local list = {}
	for _, member in self._members do
		if member.Status == "Present" then
			table.insert(list, member)
		end
	end
	table.sort(list, function(a, b)
		return a.Order < b.Order
	end)
	return list
end

local function getMember(self: Session, userId: number): Member
	local member = self._members[userId]
	if member == nil then
		self._order += 1
		local created: Member = { UserId = userId, Player = nil, Status = "Expected", Order = self._order }
		self._members[userId] = created
		return created
	end
	return member
end

local function refreshLeader(self: Session)
	local present = presentMembers(self)
	local leader: Player? = nil
	local party = self._party
	if party and party.Leader then
		local designated = self._members[party.Leader]
		if designated and designated.Status == "Present" then
			leader = designated.Player
		end
	end
	if leader == nil and present[1] then
		leader = present[1].Player
	end
	if leader ~= self._leader then
		self._leader = leader
		setShared(self, "Leader", if leader then leader.UserId else nil)
		self.LeaderChanged:Fire(leader)
	end
end

local function runObserver(observer: Observer, player: Player)
	local ok, cleanup = xpcall(observer.callback, debug.traceback, player)
	if not ok then
		warn(`[NovaCoop.Session] ObserveMembers callback errored: {cleanup}`)
	elseif type(cleanup) == "function" then
		if observer.connected and player.Parent == Players then
			observer.cleanups[player] = cleanup
		else
			cleanup()
		end
	end
end

local function runCleanup(observer: Observer, player: Player)
	local cleanup = observer.cleanups[player]
	if cleanup then
		observer.cleanups[player] = nil
		local ok, err = xpcall(cleanup :: any, debug.traceback)
		if not ok then
			warn(`[NovaCoop.Session] ObserveMembers cleanup errored: {err}`)
		end
	end
end

-- State ----------------------------------------------------------------------------------------

local function setState(self: Session, state: SessionState)
	local old: SessionState = self.State
	if old == state then
		return
	end
	self.State = state
	setShared(self, "State", state)
	self.StateChanged:Fire(state, old)
end

local function isReady(self: Session): boolean
	local party = self._party
	if party then
		for _, member in self._members do
			if member.Status == "Expected" then
				return false
			end
		end
		return #presentMembers(self) > 0
	end
	return #presentMembers(self) >= self._settings.TestPartySize
end

local function checkReady(self: Session)
	if self.State == "Waiting" and self._settings.AutoBegin and isReady(self) then
		self:Begin()
	end
end

local function checkReplay(self: Session)
	if self.State ~= "Completed" and self.State ~= "Failed" then
		return
	end
	if self._settings.ReplayRule == "Leader" then
		local leader = self._leader
		if leader and self._votes[leader.UserId] then
			self:Replay()
		end
		return
	end
	local present = presentMembers(self)
	if #present == 0 then
		return
	end
	for _, member in present do
		if not self._votes[member.UserId] then
			return
		end
	end
	self:Replay()
end

local function onArrival(self: Session, player: Player)
	if self._party == nil then
		local party = readParty(Teleport.GetTeleportData(player, self._settings.AcceptPartyFrom))
		if party then
			self._party = party
			for _, userId in party.Members do
				publishMember(self, getMember(self, userId))
			end
			setShared(self, "PartyId", party.Id)
		end
	end

	local member = getMember(self, player.UserId)
	member.Player = player
	member.Status = "Present"
	publishMember(self, member)
	local shared = self._shared
	if shared then
		shared:Add(player)
	end
	refreshLeader(self)
	self.MemberAdded:Fire(player)
	for _, observer in table.clone(self._observers) do
		if observer.connected then
			task.spawn(runObserver, observer, player)
		end
	end

	if self.State == "Waiting" and self._arrivalTimer == nil and self._settings.AutoBegin then
		local timeout = self._settings.ArrivalTimeout
		setShared(self, "StartBy", now() + timeout)
		self._arrivalTimer = task.delay(timeout, function()
			self._arrivalTimer = nil
			if self.State == "Waiting" and #presentMembers(self) > 0 then
				self:Begin()
			end
		end)
	end
	checkReady(self)
end

local function onDeparture(self: Session, player: Player)
	self._returning[player] = nil
	local member = self._members[player.UserId]
	if member == nil or member.Player ~= player then
		return
	end
	member.Player = nil
	member.Status = "Left"
	publishMember(self, member)
	if self._votes[player.UserId] then
		self._votes[player.UserId] = nil
		publishVotes(self)
	end
	for _, observer in self._observers do
		runCleanup(observer, player)
	end
	refreshLeader(self)
	self.MemberRemoved:Fire(player)
	checkReplay(self)
end

local function scheduleAutoReturn(self: Session)
	cancel(self._returnTimer)
	self._returnTimer = nil
	local delay = self._settings.AutoReturnAfter
	if delay == nil then
		setShared(self, "ReturnAt", nil)
		return
	end
	setShared(self, "ReturnAt", now() + delay)
	self._returnTimer = task.delay(delay, function()
		self._returnTimer = nil
		if self.State == "Completed" or self.State == "Failed" then
			self:ReturnToLobby()
		end
	end)
end

local function finish(self: Session, state: SessionState, result: { [string]: any }?)
	self._result = result
	table.clear(self._votes)
	publishVotes(self)
	setShared(self, "Result", result)
	setShared(self, "EndedAt", now())
	setState(self, state)
	scheduleAutoReturn(self)
	self.Ended:Fire(state, result)
end

local function returnFailed(self: Session, player: Player, message: string)
	self._returning[player] = nil
	if player.Parent ~= Players then
		return
	end
	if self._settings.KickOnReturnFailure then
		player:Kick(RETURN_KICK)
	else
		notify(player, "ReturnFailed", message)
	end
end

-- Public API -------------------------------------------------------------------------------

--[=[ Creates the session. Connect to its signals, then call Start. ]=]
function Session.new(config: Config?): Session
	local self = setmetatable(
		{
			State = "Waiting" :: SessionState,
			Round = 0,

			MemberAdded = Signal.new(),
			MemberRemoved = Signal.new(),
			LeaderChanged = Signal.new(),
			StateChanged = Signal.new(),
			Began = Signal.new(),
			Ended = Signal.new(),

			_settings = resolve(config),
			_party = nil,
			_members = {},
			_order = 0,
			_leader = nil,
			_result = nil,
			_votes = {},
			_returning = {},
			_observers = {},
			_shared = nil,
			_connections = {},
			_teleportFailed = nil,
			_arrivalTimer = nil,
			_returnTimer = nil,
			_started = false,
			_destroyed = false,
		} :: Fields,
		Session
	)
	return self
end

--[=[ Starts handling players (including those already here). Only one Session may run. ]=]
function Session.Start(self: Session)
	if self._started or self._destroyed then
		return
	end
	assert(active == nil, "[NovaCoop.Session] another Session is already running")
	active = self
	self._started = true
	Net.Event(NOTICE_REMOTE) -- exists before any client waits for it
	self._shared = SharedState.new(CHANNEL, {
		State = self.State,
		Round = 0,
		Members = {},
		ReplayVotes = {},
		ReplayRule = self._settings.ReplayRule,
	})

	table.insert(
		self._connections,
		Players.PlayerAdded:Connect(function(player: Player)
			onArrival(self, player)
		end)
	)
	table.insert(
		self._connections,
		Players.PlayerRemoving:Connect(function(player: Player)
			onDeparture(self, player)
		end)
	)
	table.insert(
		self._connections,
		Net.OnServerEvent(COMMAND_REMOTE, { Net.OneOf({ "VoteReplay", "Return" }) }, function(player, command)
			if command == "VoteReplay" then
				self:VoteReplay(player)
			elseif command == "Return" then
				task.spawn(self.ReturnToLobby, self, { player })
			end
		end, { RateLimit = 2, Burst = 4 })
	)
	self._teleportFailed = Teleport.Failed:Connect(function(player: Player, reason: string, message: string)
		if self._returning[player] then
			returnFailed(self, player, `{reason}: {message}`)
		end
	end)
	for _, player in Players:GetPlayers() do
		onArrival(self, player)
	end
end

--[=[ Begins the run: Waiting -> Running. Called for you unless AutoBegin is false. ]=]
function Session.Begin(self: Session): boolean
	if self.State ~= "Waiting" or self._destroyed then
		return false
	end
	cancel(self._arrivalTimer)
	self._arrivalTimer = nil
	setShared(self, "StartBy", nil)
	self.Round += 1
	setShared(self, "Round", self.Round)
	setShared(self, "BeganAt", now())
	setState(self, "Running")
	self.Began:Fire(self.Round)
	return true
end

--[=[
	Ends the run successfully. `result` is replicated to every member, so keep it to plain
	data (string keys, numbers, strings, booleans): for example { Ending = "Warm" }.
]=]
function Session.Complete(self: Session, result: { [string]: any }?): boolean
	if self.State ~= "Running" then
		return false
	end
	finish(self, "Completed", result)
	return true
end

--[=[ Ends the run unsuccessfully. ]=]
function Session.Fail(self: Session, reason: string?): boolean
	if self.State ~= "Running" then
		return false
	end
	finish(self, "Failed", { Reason = reason })
	return true
end

--[=[ Starts a new round straight away (Completed/Failed -> Running). ]=]
function Session.Replay(self: Session): boolean
	if (self.State ~= "Completed" and self.State ~= "Failed") or self._destroyed then
		return false
	end
	cancel(self._returnTimer)
	self._returnTimer = nil
	self._result = nil
	table.clear(self._votes)
	publishVotes(self)
	setShared(self, "Result", nil)
	setShared(self, "EndedAt", nil)
	setShared(self, "ReturnAt", nil)
	self.Round += 1
	setShared(self, "Round", self.Round)
	setShared(self, "BeganAt", now())
	setState(self, "Running")
	self.Began:Fire(self.Round)
	return true
end

--[=[
	Records `player`'s vote to play again once the run has ended. With ReplayRule "Leader" the
	leader's vote replays; with "Everyone" every present member must vote.
]=]
function Session.VoteReplay(self: Session, player: Player): boolean
	if self.State ~= "Completed" and self.State ~= "Failed" then
		return false
	end
	local member = self._members[player.UserId]
	if member == nil or member.Player ~= player or self._returning[player] then
		return false
	end
	if not self._votes[player.UserId] then
		self._votes[player.UserId] = true
		publishVotes(self)
	end
	checkReplay(self)
	return true
end

--[=[
	Teleports `players` (default: every present member) to LobbyPlaceId. Yields. In Studio the
	teleport is simulated and players get a "Simulated" notice. Players who can't be sent are
	kicked with a rejoin message (or told, when KickOnReturnFailure is false).
]=]
function Session.ReturnToLobby(self: Session, players: { Player }?): Teleport.Result?
	local group = {}
	local candidates: { Player } = players or self:GetMembers()
	for _, player in candidates do
		if player.Parent == Players and not self._returning[player] then
			table.insert(group, player)
		end
	end
	if #group == 0 then
		return nil
	end
	local placeId = self._settings.LobbyPlaceId
	if placeId == nil then
		warn("[NovaCoop.Session] ReturnToLobby needs Config.LobbyPlaceId")
		return nil
	end
	for _, player in group do
		self._returning[player] = true
		if self._votes[player.UserId] then
			self._votes[player.UserId] = nil
			publishVotes(self)
		end
	end
	local party = self._party
	local data: { [string]: any } = {
		NovaCoopReturn = {
			PartyId = if party then party.Id else nil,
			Round = self.Round,
			State = self.State,
			Result = self._result,
		},
	}
	local custom = self._settings.ReturnData
	if custom then
		local ok, extra = xpcall(custom, debug.traceback, self)
		if ok then
			data.Custom = extra
		else
			warn(`[NovaCoop.Session] ReturnData errored: {extra}`)
		end
	end

	local result = Teleport.ToPlace(placeId, group, { Data = data })
	for _, player in group do
		if not result.Success then
			returnFailed(self, player, result.Error or "Teleport failed")
		elseif result.Simulated or table.find(result.Players, player) == nil then
			self._returning[player] = nil
			if result.Simulated then
				notify(player, "Simulated", "Teleports don't work in Studio; you would be back in the lobby now")
			end
		end
	end
	checkReplay(self)
	return result
end

function Session.GetParty(self: Session): Party?
	return self._party
end

function Session.GetLeader(self: Session): Player?
	return self._leader
end

function Session.GetResult(self: Session): { [string]: any }?
	return self._result
end

--[=[ Present members, in the order they arrived. ]=]
function Session.GetMembers(self: Session): { Player }
	local list = {}
	for _, member in presentMembers(self) do
		local player = member.Player
		if player then
			table.insert(list, player)
		end
	end
	return list
end

--[=[ Every member record, including Expected and Left ones. ]=]
function Session.GetMemberRecords(self: Session): { Member }
	local list = {}
	for _, member in self._members do
		table.insert(list, table.clone(member))
	end
	table.sort(list, function(a, b)
		return a.Order < b.Order
	end)
	return list
end

function Session.IsMember(self: Session, player: Player): boolean
	local member = self._members[player.UserId]
	return member ~= nil and member.Player == player
end

function Session.IsRunning(self: Session): boolean
	return self.State == "Running"
end

--[=[
	Calls `callback(player)` for every present member, now and as they arrive. If it returns
	a function, that runs when the player leaves (or the connection is disconnected).
]=]
function Session.ObserveMembers(self: Session, callback: (player: Player) -> (() -> ())?): Connection
	local observer: Observer = { callback = callback, cleanups = {}, connected = true }
	table.insert(self._observers, observer)
	for _, player in self:GetMembers() do
		task.spawn(runObserver, observer, player)
	end
	local connection = { Connected = true }
	function connection.Disconnect(this: any)
		if not this.Connected then
			return
		end
		this.Connected = false
		observer.connected = false
		local index = table.find(self._observers, observer)
		if index then
			table.remove(self._observers, index)
		end
		for player in table.clone(observer.cleanups) do
			runCleanup(observer, player)
		end
	end
	return (connection :: any) :: Connection
end

function Session.Destroy(self: Session)
	if self._destroyed then
		return
	end
	self._destroyed = true
	cancel(self._arrivalTimer)
	cancel(self._returnTimer)
	for _, connection in self._connections do
		connection:Disconnect()
	end
	local teleportFailed = self._teleportFailed
	if teleportFailed then
		teleportFailed:Disconnect()
	end
	for _, observer in table.clone(self._observers) do
		observer.connected = false
		for player in table.clone(observer.cleanups) do
			runCleanup(observer, player)
		end
	end
	table.clear(self._observers)
	local shared = self._shared
	if shared then
		shared:Destroy()
		self._shared = nil
	end
	if active == self then
		active = nil
	end
	for _, signal in
		{ self.MemberAdded, self.MemberRemoved, self.LeaderChanged, self.StateChanged, self.Began, self.Ended } :: { any }
	do
		signal:Destroy()
	end
end

return Session
