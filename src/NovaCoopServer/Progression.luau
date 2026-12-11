--!strict
--[[
	Progression

	Runs a ProgressDefinition for the party: stats (shared and per player), flags, chapters,
	objectives and milestones, mirrored to every member for your UI (ProgressionClient).

		local Story = require(ReplicatedStorage.Shared.Story) -- a ProgressDefinition
		local progression = Progression.new(Story, { Session = session })

		progression.Started:Connect(function()
			progression:SetStat("Heat", 5) -- per-run setup goes here, not in session.Began
		end)
		progression.ChapterStarted:Connect(function(chapter)
			-- open doors, start a cutscene... (chapter.Id, chapter.Data)
		end)
		progression:Start()

		-- in your interaction code
		progression:AddStat("Sparks", 1, player)   -- Player stat: pass the player
		progression:AddStat("Heat", 3, player)     -- Team stat: the player is credited
		progression:Progress("FindRocks", 1)       -- objective without a stat
		if progression:SpendStat("Sparks", 10, player) then ... end

	Runs
	  With a Session, a run starts (from a clean slate) every time the session begins a round,
	  and changes are ignored while the session isn't Running. Without one, Start() begins a
	  run right away and Restart() begins a new one. Finishing the last chapter fires
	  Finished and, with a Session, completes it (CompleteSession = false to do that
	  yourself, e.g. after an ending cutscene; or give the last chapter AutoAdvance = false
	  and call Advance() when the ending is done).

	  Outside a run (before it starts, after it finishes, while the session is over) every
	  change is ignored: AddStat/SetStat return the unchanged value, the rest return false.

	Who counts
	  The session's present members (everyone in the server without a session). Player
	  stats are kept by user id for the whole run, so a player who reconnects gets theirs
	  back. "Each" objectives wait for every present member; if the last one missing
	  disconnects, the objective completes. Completed objectives stay completed.

	Objectives only count progress while active: in a Sequential chapter, picking something
	up before its objective starts doesn't count it (use a stat with Mode "Reach" if it
	should).

	Signals fire after each change has been fully applied, in order, so a handler always
	sees a consistent state and may change progression itself.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local NovaKit = ReplicatedStorage.NovaKit
local Signal = require(NovaKit.Packages.Signal)

local ProgressDefinition = require(ReplicatedStorage.NovaCoop.ProgressDefinition)
local Session = require(script.Parent.Session)
local SharedState = require(script.Parent.SharedState)

type Definition = ProgressDefinition.Definition
type Stat = ProgressDefinition.Stat
type Objective = ProgressDefinition.Objective
type Chapter = ProgressDefinition.Chapter
type Milestone = ProgressDefinition.Milestone

export type FlagValue = boolean | number | string

export type Options = {
	Session: Session.Session?, -- run once per session round, for its members
	CompleteSession: boolean?, -- complete the session when the last chapter finishes (default true)
}

type ObjectiveRun = {
	Def: Objective,
	Active: boolean,
	Done: boolean,
	Progress: number, -- team progress; for "Each" the slowest present player's
	Players: { [number]: number }, -- per-player progress ("Each" objectives)
	Dirty: boolean,
}

type PlayerRecord = {
	Stats: { [string]: number },
	Flags: { [string]: FlagValue },
	Milestones: { [string]: boolean },
}

local CHANNEL = "NovaCoopProgress"

local Progression = {}
Progression.__index = Progression

type Fields = {
	Definition: Definition,

	Started: Signal.Signal<number>,
	StatChanged: Signal.Signal<string, number, number, Player?>,
	FlagChanged: Signal.Signal<string, FlagValue?, Player?>,
	ObjectiveStarted: Signal.Signal<Objective>,
	ObjectiveProgressed: Signal.Signal<Objective, number, Player?>,
	ObjectiveCompleted: Signal.Signal<Objective>,
	ChapterStarted: Signal.Signal<Chapter>,
	ChapterCompleted: Signal.Signal<Chapter>,
	MilestoneReached: Signal.Signal<Milestone, Player?>,
	Finished: Signal.Signal<>,

	_session: Session.Session?,
	_completeSession: boolean,
	_milestonesByStat: { [string]: { Milestone } },
	_run: number,
	_running: boolean,
	_finished: boolean,
	_chapter: Chapter?,
	_chapterComplete: boolean,
	_entry: number,
	_objectives: { ObjectiveRun },
	_objectiveById: { [string]: ObjectiveRun },
	_completed: { [string]: boolean },
	_teamStats: { [string]: number },
	_flags: { [string]: FlagValue },
	_milestones: { [string]: boolean },
	_players: { [number]: PlayerRecord },
	_contributions: { [string]: { [number]: number } },
	_present: { [Player]: boolean },
	_shared: SharedState.SharedState?,
	_queue: { () -> () },
	_flushing: boolean,
	_connections: { RBXScriptConnection },
	_sessionConnections: { { Disconnect: (any) -> () } },
	_started: boolean,
	_destroyed: boolean,
}

export type Progression = typeof(setmetatable({} :: Fields, Progression))

local active: Progression? = nil

local function fail(message: string): never
	error(`[NovaCoop.Progression] {message}`, 3)
end

local function checkAmount(value: any, what: string)
	if type(value) ~= "number" or value ~= value or math.abs(value) == math.huge then
		fail(`{what} must be a finite number, got {tostring(value)}`)
	end
end

local function checkFlag(value: any)
	local kind = type(value)
	if value ~= nil and kind ~= "boolean" and kind ~= "number" and kind ~= "string" then
		fail(`flag values must be booleans, numbers, strings or nil, got {kind}`)
	end
end

-- Events ---------------------------------------------------------------------------------------

local function emit(self: Progression, signal: any, ...: any)
	local args = table.pack(...)
	table.insert(self._queue, function()
		signal:Fire(table.unpack(args, 1, args.n))
	end)
end

-- Fires queued events in order. Events queued by handlers join the end of the same loop.
local function flush(self: Progression)
	if self._flushing then
		return
	end
	self._flushing = true
	local index = 1
	while index <= #self._queue and not self._destroyed do
		local event = self._queue[index]
		index += 1
		event()
	end
	table.clear(self._queue)
	self._flushing = false
end

-- Replication ----------------------------------------------------------------------------------

-- Writes `value` at `path` in the mirror, creating missing tables, and marks the change.
local function put(self: Progression, path: { string }, value: any)
	local shared = self._shared
	if shared == nil then
		return
	end
	local node = shared.State
	for index = 1, #path - 1 do
		local child = node[path[index]]
		if child == nil then
			local subtree = value
			for inner = #path, index + 1, -1 do
				subtree = { [path[inner]] = subtree }
			end
			node[path[index]] = subtree
			shared:Changed(table.move(path, 1, index, 1, {}))
			return
		end
		node = child
	end
	node[path[#path]] = value
	shared:Changed(path)
end

local function playerView(record: PlayerRecord): { [string]: any }
	return {
		Stats = table.clone(record.Stats),
		Flags = table.clone(record.Flags),
		Milestones = table.clone(record.Milestones),
	}
end

local function objectiveView(self: Progression, run: ObjectiveRun): { [string]: any }
	local def = run.Def
	local players: { [string]: number }? = nil
	if def.Scope == "Each" then
		local view = {}
		for player in self._present do
			view[tostring(player.UserId)] = run.Players[player.UserId] or 0
		end
		players = view
	end
	return {
		Id = def.Id,
		Text = def.Text,
		Order = def.Index,
		Progress = run.Progress,
		Target = def.Target,
		Done = run.Done,
		Active = run.Active,
		Optional = def.Optional,
		Scope = def.Scope,
		Players = players,
	}
end

local function publishChapter(self: Progression)
	local chapter = self._chapter
	put(
		self,
		{ "Chapter" },
		if chapter
			then {
				Id = chapter.Id,
				Name = chapter.Name,
				Index = chapter.Index,
				Complete = self._chapterComplete,
				Entry = self._entry,
			}
			else nil
	)
end

local function publishDirty(self: Progression)
	for _, run in self._objectives do
		if run.Dirty then
			run.Dirty = false
			put(self, { "Objectives", run.Def.Id }, objectiveView(self, run))
		end
	end
end

local function snapshot(self: Progression): { [string]: any }
	local players = {}
	for userId, record in self._players do
		players[tostring(userId)] = playerView(record)
	end
	return {
		Run = self._run,
		Finished = self._finished,
		Stats = table.clone(self._teamStats),
		Flags = {},
		Objectives = {},
		Completed = {},
		CompletedChapters = {},
		Milestones = {},
		Players = players,
		Contributions = {},
	}
end

-- Players and stats ----------------------------------------------------------------------------

local function ensurePlayer(self: Progression, userId: number): PlayerRecord
	local record = self._players[userId]
	if record == nil then
		local stats = {}
		for name, stat in self.Definition.Stats do
			if stat.Scope == "Player" then
				stats[name] = stat.Default
			end
		end
		local created: PlayerRecord = { Stats = stats, Flags = {}, Milestones = {} }
		self._players[userId] = created
		put(self, { "Players", tostring(userId) }, playerView(created))
		return created
	end
	return record
end

local function statOf(self: Progression, name: string): Stat
	local stat = self.Definition.Stats[name]
	if stat == nil then
		fail(`unknown stat "{tostring(name)}"`)
	end
	return stat
end

local function objectiveOf(self: Progression, id: string): Objective
	local def = self.Definition:GetObjective(id)
	if def == nil then
		fail(`unknown objective "{tostring(id)}"`)
	end
	return def :: Objective
end

-- The player whose value a call reads or writes (nil for Team stats).
local function ownerOf(stat: Stat, player: Player?): Player?
	if stat.Scope == "Player" then
		if typeof(player) ~= "Instance" or not (player :: Player):IsA("Player") then
			fail(`{stat.Name} is a Player stat: pass the player`)
		end
		return player
	end
	return nil
end

local function readStat(self: Progression, stat: Stat, owner: Player?): number
	if owner == nil then
		return self._teamStats[stat.Name] or stat.Default
	end
	local record = self._players[owner.UserId]
	return if record then record.Stats[stat.Name] or stat.Default else stat.Default
end

local function checkMilestones(self: Progression, stat: Stat, owner: Player?)
	local value = readStat(self, stat, owner)
	local milestones: { Milestone } = self._milestonesByStat[stat.Name] or {}
	for _, milestone in milestones do
		if value < milestone.At then
			continue
		end
		if owner == nil then
			if not self._milestones[milestone.Id] then
				self._milestones[milestone.Id] = true
				put(self, { "Milestones", milestone.Id }, true)
				emit(self, self.MilestoneReached, milestone, nil)
			end
		else
			local record = ensurePlayer(self, owner.UserId)
			if not record.Milestones[milestone.Id] then
				record.Milestones[milestone.Id] = true
				put(self, { "Players", tostring(owner.UserId), "Milestones", milestone.Id }, true)
				emit(self, self.MilestoneReached, milestone, owner)
			end
		end
	end
end

-- Objectives -----------------------------------------------------------------------------------

local function setTeamProgress(self: Progression, run: ObjectiveRun, value: number, cause: Player?)
	local progress = math.min(value, run.Def.Target)
	if progress ~= run.Progress then
		run.Progress = progress
		run.Dirty = true
		emit(self, self.ObjectiveProgressed, run.Def, progress, cause)
	end
end

local function setPlayerProgress(self: Progression, run: ObjectiveRun, player: Player, value: number)
	local progress = math.min(value, run.Def.Target)
	if progress ~= (run.Players[player.UserId] or 0) then
		run.Players[player.UserId] = progress
		run.Dirty = true
		emit(self, self.ObjectiveProgressed, run.Def, progress, player)
	end
end

-- Adds progress from a Gain stat or a manual Progress call.
local function credit(self: Progression, run: ObjectiveRun, amount: number, player: Player?)
	if run.Def.Scope == "Each" then
		if player then
			setPlayerProgress(self, run, player, (run.Players[player.UserId] or 0) + amount)
		end
	else
		setTeamProgress(self, run, run.Progress + amount, player)
	end
end

-- Re-measures a "Reach" objective from its stat and an "Each" objective's slowest player.
local function refresh(self: Progression, run: ObjectiveRun, cause: Player?)
	local def = run.Def
	if def.Stat and def.Mode == "Reach" then
		local stat = self.Definition.Stats[def.Stat]
		if stat.Scope == "Team" then
			setTeamProgress(self, run, readStat(self, stat, nil), cause)
		elseif def.Scope == "Team" then
			local total = 0
			for player in self._present do
				total += readStat(self, stat, player)
			end
			setTeamProgress(self, run, total, cause)
		else
			for player in self._present do
				setPlayerProgress(self, run, player, readStat(self, stat, player))
			end
		end
	end
	if def.Scope == "Each" then
		local slowest: number? = nil
		for player in self._present do
			local value = run.Players[player.UserId] or 0
			if slowest == nil or value < slowest then
				slowest = value
			end
		end
		local progress = slowest or 0
		if progress ~= run.Progress then
			run.Progress = progress
			run.Dirty = true
		end
	end
end

local function completeObjective(self: Progression, run: ObjectiveRun)
	run.Done = true
	run.Active = false
	run.Dirty = true
	self._completed[run.Def.Id] = true
	put(self, { "Completed", run.Def.Id }, true)
	emit(self, self.ObjectiveCompleted, run.Def)
end

-- Chapters -------------------------------------------------------------------------------------

local function isLive(self: Progression): boolean
	if not self._running or self._destroyed then
		return false
	end
	local session = self._session
	return session == nil or session.State == "Running"
end

local function finish(self: Progression)
	self._running = false
	self._finished = true
	put(self, { "Finished" }, true)
	emit(self, self.Finished)
	local session = self._session
	if session and self._completeSession then
		table.insert(self._queue, function()
			if session.State == "Running" then
				session:Complete()
			end
		end)
	end
end

local function enterChapter(self: Progression, index: number)
	local chapter = self.Definition.Chapters[index]
	if chapter == nil then
		finish(self)
		return
	end
	self._chapter = chapter
	self._chapterComplete = false
	self._entry += 1
	self._objectives = {}
	self._objectiveById = {}
	for _, def in chapter.Objectives do
		local run: ObjectiveRun = { Def = def, Active = false, Done = false, Progress = 0, Players = {}, Dirty = true }
		table.insert(self._objectives, run)
		self._objectiveById[def.Id] = run
		if self._completed[def.Id] then
			self._completed[def.Id] = nil -- re-entering a chapter starts its objectives over
			put(self, { "Completed", def.Id }, nil)
		end
	end
	put(self, { "CompletedChapters", chapter.Id }, nil)
	put(self, { "Objectives" }, {})
	publishChapter(self)
	emit(self, self.ChapterStarted, chapter)
end

-- Starts objectives that are due, completes the ones that are done, and moves through
-- chapters until nothing changes.
local function settle(self: Progression, cause: Player?)
	while isLive(self) and not self._chapterComplete do
		local chapter = self._chapter
		if chapter == nil then
			break
		end

		local blocked = false
		for _, run in self._objectives do
			if run.Done then
				continue
			end
			if not run.Active and (run.Def.Optional or not chapter.Sequential or not blocked) then
				run.Active = true
				run.Dirty = true
				emit(self, self.ObjectiveStarted, run.Def)
			end
			if not run.Def.Optional then
				blocked = true
			end
		end

		local completedAny = false
		for _, run in self._objectives do
			if run.Active then
				refresh(self, run, cause)
				if run.Progress >= run.Def.Target then
					completeObjective(self, run)
					completedAny = true
				end
			end
		end
		if completedAny then
			continue -- a Sequential chapter may have the next objective to start
		end

		for _, run in self._objectives do
			if not run.Done and not run.Def.Optional then
				publishDirty(self)
				return
			end
		end

		self._chapterComplete = true
		for _, run in self._objectives do
			if run.Active then
				run.Active = false -- optional objectives end with their chapter
				run.Dirty = true
			end
		end
		publishChapter(self)
		put(self, { "CompletedChapters", chapter.Id }, true)
		emit(self, self.ChapterCompleted, chapter)
		if chapter.AutoAdvance then
			publishDirty(self)
			enterChapter(self, chapter.Index + 1)
		end
	end
	publishDirty(self)
end

local function commit(self: Progression, cause: Player?)
	settle(self, cause)
	flush(self)
end

-- Writes a stat (clamped) and applies what follows from an increase. Returns the new value.
local function writeStat(self: Progression, stat: Stat, owner: Player?, credited: Player?, value: number): number
	local old = readStat(self, stat, owner)
	local new = math.clamp(value, stat.Min, stat.Max)
	if new == old then
		return old
	end
	if owner then
		ensurePlayer(self, owner.UserId).Stats[stat.Name] = new
		put(self, { "Players", tostring(owner.UserId), "Stats", stat.Name }, new)
	else
		self._teamStats[stat.Name] = new
		put(self, { "Stats", stat.Name }, new)
	end
	emit(self, self.StatChanged, stat.Name, new, old, owner or credited)

	local gained = new - old
	if gained > 0 then
		if owner == nil and credited then
			local byPlayer = self._contributions[stat.Name]
			if byPlayer == nil then
				byPlayer = {}
				self._contributions[stat.Name] = byPlayer
			end
			local total = (byPlayer[credited.UserId] or 0) + gained
			byPlayer[credited.UserId] = total
			put(self, { "Contributions", stat.Name, tostring(credited.UserId) }, total)
		end
		for _, run in self._objectives do
			if run.Active and run.Def.Stat == stat.Name and run.Def.Mode == "Gain" then
				credit(self, run, gained, owner or credited)
			end
		end
		checkMilestones(self, stat, owner)
	end
	return new
end

-- Members --------------------------------------------------------------------------------------

local function markEachDirty(self: Progression)
	for _, run in self._objectives do
		if run.Def.Scope == "Each" then
			run.Dirty = true
		end
	end
end

local function addPresent(self: Progression, player: Player)
	if self._destroyed or self._present[player] or player.Parent ~= Players then
		return
	end
	self._present[player] = true
	local shared = self._shared
	if shared and self._session then
		shared:Add(player)
	end
	ensurePlayer(self, player.UserId)
	if isLive(self) then
		for _, stat in self.Definition.Stats do
			if stat.Scope == "Player" then
				checkMilestones(self, stat, player)
			end
		end
	end
	markEachDirty(self)
	commit(self)
end

local function removePresent(self: Progression, player: Player)
	if not self._present[player] then
		return
	end
	self._present[player] = nil
	markEachDirty(self)
	commit(self)
end

-- Public API -------------------------------------------------------------------------------

--[=[
	Creates the runner for `definition` (a ProgressDefinition, or a spec table to validate).
	Connect to its signals, then call Start.
]=]
function Progression.new(definition: Definition | ProgressDefinition.Spec, options: Options?): Progression
	local given: Options = options or {}
	local resolved: Definition = if ProgressDefinition.is(definition)
		then definition :: Definition
		else ProgressDefinition.new(definition :: ProgressDefinition.Spec)

	local byStat: { [string]: { Milestone } } = {}
	for _, milestone in resolved.Milestones do
		local list = byStat[milestone.Stat]
		if list == nil then
			list = {}
			byStat[milestone.Stat] = list
		end
		table.insert(list, milestone)
	end

	local self = setmetatable(
		{
			Definition = resolved,

			Started = Signal.new(),
			StatChanged = Signal.new(),
			FlagChanged = Signal.new(),
			ObjectiveStarted = Signal.new(),
			ObjectiveProgressed = Signal.new(),
			ObjectiveCompleted = Signal.new(),
			ChapterStarted = Signal.new(),
			ChapterCompleted = Signal.new(),
			MilestoneReached = Signal.new(),
			Finished = Signal.new(),

			_session = given.Session,
			_completeSession = given.CompleteSession ~= false,
			_milestonesByStat = byStat,
			_run = 0,
			_running = false,
			_finished = false,
			_chapter = nil,
			_chapterComplete = false,
			_entry = 0,
			_objectives = {},
			_objectiveById = {},
			_completed = {},
			_teamStats = {},
			_flags = {},
			_milestones = {},
			_players = {},
			_contributions = {},
			_present = {},
			_shared = nil,
			_queue = {},
			_flushing = false,
			_connections = {},
			_sessionConnections = {},
			_started = false,
			_destroyed = false,
		} :: Fields,
		Progression
	)
	for name, stat in resolved.Stats do
		if stat.Scope == "Team" then
			self._teamStats[name] = stat.Default
		end
	end
	return self
end

--[=[
	Starts tracking players and mirroring state. With a Session, runs begin when it begins a
	round (immediately if it is already running); without one, the first run begins now.
	Only one Progression may run per server.
]=]
function Progression.Start(self: Progression)
	if self._started or self._destroyed then
		return
	end
	assert(active == nil, "[NovaCoop.Progression] another Progression is already running")
	active = self
	self._started = true
	local session = self._session
	self._shared = SharedState.new(CHANNEL, snapshot(self), { Everyone = session == nil })

	if session then
		table.insert(
			self._sessionConnections,
			session:ObserveMembers(function(player: Player)
				addPresent(self, player)
				return function()
					removePresent(self, player)
				end
			end)
		)
		table.insert(
			self._sessionConnections,
			session.Began:Connect(function()
				self:Restart()
			end)
		)
		if session.State == "Running" then
			self:Restart()
		end
	else
		table.insert(
			self._connections,
			Players.PlayerAdded:Connect(function(player: Player)
				addPresent(self, player)
			end)
		)
		table.insert(
			self._connections,
			Players.PlayerRemoving:Connect(function(player: Player)
				removePresent(self, player)
			end)
		)
		for _, player in Players:GetPlayers() do
			addPresent(self, player)
		end
		self:Restart()
	end
end

--[=[
	Begins a new run from a clean slate: stats back to their defaults, flags and milestones
	cleared, first chapter started. Done for you when a Session begins a round.
]=]
function Progression.Restart(self: Progression)
	if not self._started or self._destroyed then
		return
	end
	self._run += 1
	self._running = true
	self._finished = false
	self._chapter = nil
	self._chapterComplete = false
	self._objectives = {}
	self._objectiveById = {}
	table.clear(self._completed)
	table.clear(self._flags)
	table.clear(self._milestones)
	table.clear(self._players)
	table.clear(self._contributions)
	for name, stat in self.Definition.Stats do
		if stat.Scope == "Team" then
			self._teamStats[name] = stat.Default
		end
	end
	for player in self._present do
		local stats = {}
		for name, stat in self.Definition.Stats do
			if stat.Scope == "Player" then
				stats[name] = stat.Default
			end
		end
		self._players[player.UserId] = { Stats = stats, Flags = {}, Milestones = {} }
	end
	local shared = self._shared
	if shared then
		shared:Replace(snapshot(self))
	end

	emit(self, self.Started, self._run)
	for _, stat in self.Definition.Stats do
		if stat.Scope == "Team" then
			checkMilestones(self, stat, nil)
		else
			for player in self._present do
				checkMilestones(self, stat, player)
			end
		end
	end
	enterChapter(self, 1)
	commit(self)
end

--[=[
	Adds `amount` (may be negative) to a stat, clamped to its Min/Max, and returns the new
	value. Player stats need `player`; for Team stats `player` is optional and credited as
	the contributor.
]=]
function Progression.AddStat(self: Progression, name: string, amount: number, player: Player?): number
	local stat = statOf(self, name)
	local owner = ownerOf(stat, player)
	checkAmount(amount, "amount")
	if not isLive(self) then
		return readStat(self, stat, owner)
	end
	local value = writeStat(self, stat, owner, player, readStat(self, stat, owner) + amount)
	commit(self, player)
	return value
end

--[=[ Sets a stat (clamped) and returns the new value. An increase counts as a gain. ]=]
function Progression.SetStat(self: Progression, name: string, value: number, player: Player?): number
	local stat = statOf(self, name)
	local owner = ownerOf(stat, player)
	checkAmount(value, "value")
	if not isLive(self) then
		return readStat(self, stat, owner)
	end
	local new = writeStat(self, stat, owner, player, value)
	commit(self, player)
	return new
end

--[=[
	Subtracts `amount` if the stat can afford it without going below its Min. Returns
	whether it did: use it for purchases and upgrades.
]=]
function Progression.SpendStat(self: Progression, name: string, amount: number, player: Player?): boolean
	local stat = statOf(self, name)
	local owner = ownerOf(stat, player)
	checkAmount(amount, "amount")
	if amount < 0 then
		fail("SpendStat amount must not be negative")
	end
	if not isLive(self) then
		return false
	end
	local current = readStat(self, stat, owner)
	if current - amount < stat.Min then
		return false
	end
	writeStat(self, stat, owner, player, current - amount)
	commit(self, player)
	return true
end

--[=[ A stat's value. Player stats need `player`. ]=]
function Progression.GetStat(self: Progression, name: string, player: Player?): number
	local stat = statOf(self, name)
	return readStat(self, stat, ownerOf(stat, player))
end

--[=[
	How much each player added to a Team stat this run (only calls that passed a player),
	keyed by user id.
]=]
function Progression.GetContributions(self: Progression, name: string): { [number]: number }
	statOf(self, name)
	return table.clone(self._contributions[name] or {})
end

--[=[
	Sets a flag: a free-form story value (boolean, number or string; nil clears it). With
	`player` it belongs to that player. Flags reset with each run. Returns false outside a run.
]=]
function Progression.SetFlag(self: Progression, name: string, value: FlagValue?, player: Player?): boolean
	if type(name) ~= "string" or name == "" then
		fail("flag names must be non-empty strings")
	end
	checkFlag(value)
	if not isLive(self) then
		return false
	end
	if player then
		local record = ensurePlayer(self, player.UserId)
		if record.Flags[name] == value then
			return true
		end
		record.Flags[name] = value :: any
		put(self, { "Players", tostring(player.UserId), "Flags", name }, value)
	else
		if self._flags[name] == value then
			return true
		end
		self._flags[name] = value :: any
		put(self, { "Flags", name }, value)
	end
	emit(self, self.FlagChanged, name, value, player)
	commit(self, player)
	return true
end

function Progression.GetFlag(self: Progression, name: string, player: Player?): FlagValue?
	if player then
		local record = self._players[player.UserId]
		return if record then record.Flags[name] else nil
	end
	return self._flags[name]
end

--[=[
	Adds progress to an objective that isn't tied to a stat. "Each" objectives need the
	player. Returns false when the objective isn't active (not started yet, done, or in
	another chapter).
]=]
function Progression.Progress(self: Progression, id: string, amount: number?, player: Player?): boolean
	local def = objectiveOf(self, id)
	if def.Stat then
		fail(`objective "{id}" follows the stat {def.Stat}: change the stat instead`)
	end
	if def.Scope == "Each" and player == nil then
		fail(`objective "{id}" counts each player: pass the player`)
	end
	local step = amount or 1
	checkAmount(step, "amount")
	if step <= 0 then
		fail("Progress amount must be positive")
	end
	local run = self._objectiveById[id]
	if not isLive(self) or run == nil or not run.Active then
		return false
	end
	credit(self, run, step, player)
	commit(self, player)
	return true
end

--[=[ Completes an objective of the current chapter outright (e.g. a debug skip or a scripted event). ]=]
function Progression.CompleteObjective(self: Progression, id: string): boolean
	objectiveOf(self, id)
	local run = self._objectiveById[id]
	if not isLive(self) or run == nil or run.Done or self._chapterComplete then
		return false
	end
	run.Progress = run.Def.Target
	completeObjective(self, run)
	commit(self)
	return true
end

--[=[
	Moves on from a completed chapter whose AutoAdvance is false. Returns false if the
	current chapter isn't complete.
]=]
function Progression.Advance(self: Progression): boolean
	local chapter = self._chapter
	if not isLive(self) or chapter == nil or not self._chapterComplete then
		return false
	end
	enterChapter(self, chapter.Index + 1)
	commit(self)
	return true
end

--[=[
	Jumps to a chapter (by id or position), starting its objectives over. For branches,
	checkpoints and testing. Doesn't complete the chapter being left.
]=]
function Progression.GoToChapter(self: Progression, idOrIndex: string | number): boolean
	local chapter = self.Definition:GetChapter(idOrIndex)
	if chapter == nil then
		return fail(`unknown chapter {tostring(idOrIndex)}`)
	end
	if not isLive(self) then
		return false
	end
	enterChapter(self, chapter.Index)
	commit(self)
	return true
end

function Progression.GetChapter(self: Progression): Chapter?
	return self._chapter
end

function Progression.IsChapterComplete(self: Progression): boolean
	return self._chapterComplete
end

--[=[
	An objective's progress and target. For "Each" objectives pass a player for theirs;
	without one you get the slowest present player's.
]=]
function Progression.GetProgress(self: Progression, id: string, player: Player?): (number, number)
	local def = objectiveOf(self, id)
	local run = self._objectiveById[id]
	if run == nil then
		return (if self._completed[id] then def.Target else 0), def.Target
	end
	if player and def.Scope == "Each" then
		return run.Players[player.UserId] or 0, def.Target
	end
	return run.Progress, def.Target
end

--[=[ True once the objective has been completed this run. ]=]
function Progression.IsObjectiveComplete(self: Progression, id: string): boolean
	return self._completed[id] == true
end

function Progression.IsObjectiveActive(self: Progression, id: string): boolean
	local run = self._objectiveById[id]
	return run ~= nil and run.Active
end

--[=[ True once the milestone was reached this run (pass the player for Player-stat milestones). ]=]
function Progression.HasMilestone(self: Progression, id: string, player: Player?): boolean
	if player then
		local record = self._players[player.UserId]
		return record ~= nil and record.Milestones[id] == true
	end
	return self._milestones[id] == true
end

--[=[ True while changes count: a run has started, isn't finished, and the session is running. ]=]
function Progression.IsRunning(self: Progression): boolean
	return isLive(self)
end

function Progression.IsFinished(self: Progression): boolean
	return self._finished
end

--[=[ The run number (1 for the first run, increasing with every restart or session round). ]=]
function Progression.GetRun(self: Progression): number
	return self._run
end

function Progression.Destroy(self: Progression)
	if self._destroyed then
		return
	end
	self._destroyed = true
	self._running = false
	table.clear(self._queue)
	for _, connection in self._connections do
		connection:Disconnect()
	end
	for _, connection in self._sessionConnections do
		connection:Disconnect()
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
			self.Started,
			self.StatChanged,
			self.FlagChanged,
			self.ObjectiveStarted,
			self.ObjectiveProgressed,
			self.ObjectiveCompleted,
			self.ChapterStarted,
			self.ChapterCompleted,
			self.MilestoneReached,
			self.Finished,
		} :: { any }
	do
		signal:Destroy()
	end
end

return Progression
