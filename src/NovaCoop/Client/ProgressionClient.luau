--!strict
--[[
	ProgressionClient (client)

	The run's progression for your UI: stats, the current chapter, objectives, flags and
	milestones, plus signals for the moments worth celebrating.

		ProgressionClient.ObserveStat("Heat", function(heat)
			heatBar.Size = UDim2.fromScale(heat / 1000, 1)
		end)

		ProgressionClient.ObserveObjectives(function(objectives)
			for _, objective in objectives do
				-- objective.Text, .Progress, .Target, .Done, .Active, .Optional
				-- "Each" objectives: .Mine is this player's progress, .Players everyone's
			end
		end)

		ProgressionClient.ObjectiveCompleted:Connect(function(id) playTick() end)
		ProgressionClient.ChapterStarted:Connect(function(chapter) showBanner(chapter.Name) end)

	The signals fire for changes after this player's first update, so joining mid-run
	doesn't replay old events. ChapterStarted fires for the first chapter of every new run.

	Raw paths for Get/Observe: "Run", "Finished", "Chapter" ({ Id, Name, Index, Complete }),
	"Stats.<name>" (Team stats), "Flags.<name>", "Objectives", "Completed" (ids completed
	this run), "CompletedChapters" (ids), "Milestones" (Team milestones), "Players" ({ [tostring(userId)] = { Stats,
	Flags, Milestones } }), "Contributions" ({ [stat] = { [tostring(userId)] = amount } }).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local NovaKit = ReplicatedStorage:WaitForChild("NovaKit")
local Path = require(NovaKit:WaitForChild("Path"))
local ReplicatedState = require(NovaKit:WaitForChild("Client"):WaitForChild("ReplicatedState"))
local Signal = require(NovaKit:WaitForChild("Packages"):WaitForChild("Signal"))

export type ChapterInfo = {
	Id: string,
	Name: string?,
	Index: number,
	Complete: boolean,
	Entry: number, -- changes every time a chapter is entered
}

export type ObjectiveInfo = {
	Id: string,
	Text: string?,
	Order: number,
	Progress: number, -- for "Each" objectives: the slowest present player's
	Target: number,
	Done: boolean,
	Active: boolean,
	Optional: boolean,
	Scope: "Team" | "Each",
	Players: { [string]: number }?, -- "Each": progress by tostring(userId)
	Mine: number?, -- "Each": this player's progress
}

export type Connection = ReplicatedState.Connection

local CHANNEL = "NovaCoopProgress"

local localPlayer = Players.LocalPlayer
local myKey = tostring(localPlayer.UserId)
local state = ReplicatedState.get(CHANNEL)

local ProgressionClient = {}

--[=[ The underlying ReplicatedState, for anything not wrapped here. ]=]
ProgressionClient.State = state

ProgressionClient.RunStarted = Signal.new() :: Signal.Signal<number>
ProgressionClient.ChapterStarted = Signal.new() :: Signal.Signal<ChapterInfo>
--[=[ (chapter id). Fires even when the next chapter started in the same update. ]=]
ProgressionClient.ChapterCompleted = Signal.new() :: Signal.Signal<string>
ProgressionClient.ObjectiveCompleted = Signal.new() :: Signal.Signal<string>
--[=[ (milestone id, userId): userId is nil for Team milestones, this player's id for theirs. ]=]
ProgressionClient.MilestoneReached = Signal.new() :: Signal.Signal<string, number?>
ProgressionClient.Finished = Signal.new() :: Signal.Signal<>

local function asTable(value: any): { [any]: any }
	return if type(value) == "table" then value else {}
end

function ProgressionClient.IsReady(): boolean
	return state:IsReady()
end

function ProgressionClient.Get(path: Path.Path): any
	return state:Get(path)
end

function ProgressionClient.Observe(path: Path.Path, callback: (value: any, oldValue: any) -> ()): Connection
	return state:Observe(path, callback)
end

--[=[ A stat's value: the Team stat, or for a Player stat this player's (or `userId`'s). ]=]
function ProgressionClient.GetStat(name: string, userId: number?): number?
	local team = state:Get({ "Stats", name })
	if team ~= nil then
		return team
	end
	return state:Get({ "Players", if userId then tostring(userId) else myKey, "Stats", name })
end

--[=[ Calls `callback(value)` now (once ready) and whenever GetStat(name, userId) changes. ]=]
function ProgressionClient.ObserveStat(name: string, callback: (value: number?) -> (), userId: number?): Connection
	local key = if userId then tostring(userId) else myKey
	local last: number? = nil
	local first = true
	local function update()
		local value = ProgressionClient.GetStat(name, userId)
		if first or value ~= last then
			first = false
			last = value
			callback(value)
		end
	end
	local team = state:Observe({ "Stats", name }, update)
	local own = state:OnChanged({ "Players", key, "Stats", name }, update)
	local connection = { Connected = true }
	function connection.Disconnect(this: any)
		this.Connected = false
		team:Disconnect()
		own:Disconnect()
	end
	return (connection :: any) :: Connection
end

function ProgressionClient.GetFlag(name: string, userId: number?): any
	if userId then
		return state:Get({ "Players", tostring(userId), "Flags", name })
	end
	return state:Get({ "Flags", name })
end

function ProgressionClient.GetChapter(): ChapterInfo?
	return state:Get("Chapter")
end

function ProgressionClient.ObserveChapter(callback: (chapter: ChapterInfo?) -> ()): Connection
	return state:Observe("Chapter", callback)
end

--[=[ The current chapter's objectives in definition order. ]=]
function ProgressionClient.GetObjectives(): { ObjectiveInfo }
	local list: { ObjectiveInfo } = {}
	for _, objective in asTable(state:Get("Objectives")) do
		local info = table.clone(objective)
		if info.Players then
			info.Mine = info.Players[myKey]
		end
		table.insert(list, info)
	end
	table.sort(list, function(a, b)
		return a.Order < b.Order
	end)
	return list
end

function ProgressionClient.ObserveObjectives(callback: (objectives: { ObjectiveInfo }) -> ()): Connection
	return state:Observe("Objectives", function()
		callback(ProgressionClient.GetObjectives())
	end)
end

--[=[ True once the objective was completed this run. ]=]
function ProgressionClient.IsObjectiveComplete(id: string): boolean
	return state:Get({ "Completed", id }) == true
end

--[=[ Team milestone, or a Player-stat milestone for this player (or `userId`). ]=]
function ProgressionClient.HasMilestone(id: string, userId: number?): boolean
	if state:Get({ "Milestones", id }) == true then
		return true
	end
	return state:Get({ "Players", if userId then tostring(userId) else myKey, "Milestones", id }) == true
end

--[=[ How much each player added to a Team stat this run, keyed by user id. ]=]
function ProgressionClient.GetContributions(stat: string): { [number]: number }
	local result = {}
	for key, amount in asTable(state:Get({ "Contributions", stat })) do
		local userId = tonumber(key)
		if userId then
			result[userId] = amount
		end
	end
	return result
end

-- Derived signals --------------------------------------------------------------------------
-- Each watcher takes its first value as a baseline, so joining mid-run replays nothing. When
-- a new run starts, everything in the set belongs to that run, so all of it is new.

local function newKeys(old: { [string]: any }, new: { [string]: any }): { string }
	local added = {}
	for key in new do
		if old[key] == nil then
			table.insert(added, key)
		end
	end
	table.sort(added)
	return added
end

local function watchSet(path: Path.Path, onAdded: (key: string) -> ())
	local initialized = false
	local lastRun: any = nil
	local last: { [string]: any } = {}
	state:Observe(path, function(value)
		local current = asTable(value)
		local run = state:Get("Run")
		local previous = if run == lastRun then last else {}
		last = current
		lastRun = run
		if not initialized then
			initialized = true
			return
		end
		for _, key in newKeys(previous, current) do
			onAdded(key)
		end
	end)
end

state:OnReady(function()
	local lastRun = state:Get("Run")
	state:OnChanged("Run", function(run)
		if type(run) == "number" and run ~= lastRun then
			lastRun = run
			ProgressionClient.RunStarted:Fire(run)
		end
	end)

	local chapter: ChapterInfo? = state:Get("Chapter")
	local lastEntry = if chapter then chapter.Entry else nil
	state:OnChanged("Chapter", function(value: ChapterInfo?)
		local entry = if value then value.Entry else nil
		if entry ~= lastEntry then
			lastEntry = entry
			if value then
				ProgressionClient.ChapterStarted:Fire(value)
			end
		end
	end)

	local finished = state:Get("Finished") == true
	state:OnChanged("Finished", function(value)
		local now = value == true
		if now and not finished then
			ProgressionClient.Finished:Fire()
		end
		finished = now
	end)

	watchSet("Completed", function(id)
		ProgressionClient.ObjectiveCompleted:Fire(id)
	end)
	watchSet("CompletedChapters", function(id)
		ProgressionClient.ChapterCompleted:Fire(id)
	end)
	watchSet("Milestones", function(id)
		ProgressionClient.MilestoneReached:Fire(id, nil)
	end)
	watchSet({ "Players", myKey, "Milestones" }, function(id)
		ProgressionClient.MilestoneReached:Fire(id, localPlayer.UserId)
	end)
end)

return ProgressionClient
