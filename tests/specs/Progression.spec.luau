--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Progression = require(ServerScriptService.NovaCoopServer.Progression)
local Session = require(ServerScriptService.NovaCoopServer.Session)
local ProgressDefinition = require(ReplicatedStorage.NovaCoop.ProgressDefinition)

-- Joining and leaving fire engine events whose handlers may be deferred: wait a frame.
local function join(...)
	local player = H.addPlayer(...)
	H.wait()
	return player
end

local function leave(player)
	H.removePlayer(player)
	H.wait()
end

local function story(overrides)
	local spec = {
		Stats = {
			Heat = { Max = 100 },
			Wood = { Default = 2 },
			Sparks = { Scope = "Player" },
		},
		Chapters = {
			{
				Id = "Dark",
				Name = "The power is out",
				Objectives = {
					{ Id = "FindRocks", Text = "Find two rocks", Target = 2 },
					{ Id = "Warm", Stat = "Heat", Target = 10 },
				},
			},
			{
				Id = "Embers",
				Objectives = {
					{ Id = "Gather", Stat = "Wood", Mode = "Gain", Target = 3 },
				},
			},
		},
		Milestones = {
			{ Id = "Smoke", Stat = "Heat", At = 5 },
			{ Id = "Striker", Stat = "Sparks", At = 3 },
		},
	}
	for key, value in overrides or {} do
		spec[key] = value
	end
	return ProgressDefinition.new(spec)
end

local function newProgression(definition, options)
	local progression = Progression.new(definition or story(), options)
	H.onCleanup(function()
		progression:Destroy()
	end)
	return progression
end

local function newSession(config)
	local session = Session.new(config or { LobbyPlaceId = 555 })
	H.onCleanup(function()
		session:Destroy()
	end)
	return session
end

-- Records every signal as { name, ...args } with definitions reduced to their ids.
local function record(progression)
	local log = {}
	local function simplify(value)
		if type(value) == "table" and value.Id then
			return value.Id
		end
		if typeof(value) == "Instance" then
			return value.Name
		end
		return value
	end
	for _, name in
		{
			"Started",
			"StatChanged",
			"FlagChanged",
			"ObjectiveStarted",
			"ObjectiveProgressed",
			"ObjectiveCompleted",
			"ChapterStarted",
			"ChapterCompleted",
			"MilestoneReached",
			"Finished",
		}
	do
		progression[name]:Connect(function(...)
			local entry = { name }
			for index = 1, select("#", ...) do
				entry[index + 1] = simplify((select(index, ...)))
			end
			table.insert(log, entry)
		end)
	end
	return log
end

local function names(log, filter)
	local list = {}
	for _, entry in log do
		if filter == nil or filter[entry[1]] then
			table.insert(list, table.concat(entry, " ", 1, if entry[2] ~= nil then 2 else 1))
		end
	end
	return list
end

describe("ProgressDefinition", function()
	it("indexes chapters, objectives, stats and milestones", function()
		local definition = story()
		expect(definition:GetChapter(2).Id):toBe("Embers")
		expect(definition:GetChapter("Dark").Index):toBe(1)
		local warm = definition:GetObjective("Warm")
		expect(warm.Chapter):toBe("Dark")
		expect(warm.Mode):toBe("Reach")
		expect(warm.Scope):toBe("Team")
		expect(definition:GetStat("Sparks").Scope):toBe("Player")
		expect(definition:GetStat("Heat").Max):toBe(100)
		expect(definition:GetMilestone("Smoke").At):toBe(5)
		expect(table.isfrozen(definition.Chapters[1].Objectives)):toBe(true)
	end)

	it("explains mistakes when the definition loads", function()
		local function message(spec)
			local ok, err = pcall(ProgressDefinition.new, spec)
			expect(ok):toBe(false)
			return tostring(err)
		end
		expect(message({ Chapters = {} })):toContain("at least one chapter")
		expect(message({ Chapters = { { Id = "A", Objectives = { { Id = "X", Stat = "Nope" } } } } })):toContain(
			'unknown stat "Nope"'
		)
		expect(message({ Chapters = { { Id = "A" }, { Id = "A" } } })):toContain("duplicate chapter Id")
		expect(message({
			Chapters = { { Id = "A", Objectives = { { Id = "X" } } }, { Id = "B", Objectives = { { Id = "X" } } } },
		})):toContain("duplicate objective Id")
		expect(message({
			Stats = { Heat = {} },
			Chapters = { { Id = "A", Objectives = { { Id = "X", Stat = "Heat", Scope = "Each" } } } },
		})):toContain("needs a Player stat")
		expect(message({ Stats = { Heat = { Default = 5, Max = 3 } }, Chapters = { { Id = "A" } } })):toContain(
			"Default is outside"
		)
		expect(message({ Chapters = { { Id = "A", Objectives = { { Id = "X", Target = 0 } } } } })):toContain(
			"Target must be a positive"
		)
		expect(message({ Chapters = { { Id = "A", Objectives = { { Id = "X", Mode = "Gain" } } } } })):toContain(
			"Mode needs a Stat"
		)
		expect(message({
			Stats = { Heat = {} },
			Chapters = { { Id = "A" } },
			Milestones = { { Id = "M", Stat = "Cold", At = 1 } },
		})):toContain('unknown stat "Cold"')
	end)
end)

describe("chapters and objectives", function()
	it("starts the first chapter and its objectives when it starts", function()
		join()
		local progression = newProgression()
		local log = record(progression)
		progression:Start()
		expect(names(log)):toEqual({
			"Started 1",
			"ChapterStarted Dark",
			"ObjectiveStarted FindRocks",
			"ObjectiveStarted Warm",
		})
		expect(progression:GetChapter().Id):toBe("Dark")
		expect(progression:IsObjectiveActive("FindRocks")):toBe(true)
		expect(progression:IsRunning()):toBe(true)
		expect(progression:GetRun()):toBe(1)
	end)

	it("completes objectives, then the chapter, then moves on and finishes", function()
		local player = join()
		local progression = newProgression()
		local log = record(progression)
		progression:Start()
		table.clear(log)

		expect(progression:Progress("FindRocks", 1, player)):toBe(true)
		expect({ progression:GetProgress("FindRocks") }):toEqual({ 1, 2 })
		progression:Progress("FindRocks")
		expect(progression:IsObjectiveComplete("FindRocks")):toBe(true)
		expect(progression:Progress("FindRocks")):toBe(false)
		progression:AddStat("Heat", 10, player)
		expect(names(log, { ObjectiveCompleted = true, ChapterCompleted = true, ChapterStarted = true })):toEqual({
			"ObjectiveCompleted FindRocks",
			"ObjectiveCompleted Warm",
			"ChapterCompleted Dark",
			"ChapterStarted Embers",
		})
		expect(progression:GetChapter().Id):toBe("Embers")

		table.clear(log)
		progression:AddStat("Wood", 3)
		expect(names(log, { ObjectiveCompleted = true, ChapterCompleted = true, Finished = true })):toEqual({
			"ObjectiveCompleted Gather",
			"ChapterCompleted Embers",
			"Finished",
		})
		expect(progression:IsFinished()):toBe(true)
		expect(progression:IsRunning()):toBe(false)
		expect(progression:AddStat("Heat", 5)):toBe(10)
		expect(progression:SetFlag("Late", true)):toBe(false)
	end)

	it("runs Sequential chapters one required objective at a time", function()
		join()
		local progression = newProgression(ProgressDefinition.new({
			Stats = { Heat = {} },
			Chapters = {
				{
					Id = "Steps",
					Sequential = true,
					Objectives = {
						{ Id = "One" },
						{ Id = "Bonus", Optional = true },
						{ Id = "Two", Stat = "Heat", Target = 5 },
						{ Id = "Three" },
					},
				},
			},
		}))
		progression:Start()
		expect(progression:IsObjectiveActive("One")):toBe(true)
		expect(progression:IsObjectiveActive("Bonus")):toBe(true)
		expect(progression:IsObjectiveActive("Two")):toBe(false)
		expect(progression:Progress("Three")):toBe(false)

		progression:AddStat("Heat", 7) -- Reach counts the stat's value, even from before it started
		progression:Progress("One")
		expect(progression:IsObjectiveComplete("Two")):toBe(true)
		expect(progression:IsObjectiveActive("Three")):toBe(true)
		expect(progression:IsObjectiveComplete("Bonus")):toBe(false)

		progression:Progress("Three")
		expect(progression:IsFinished()):toBe(true)
		expect(progression:IsObjectiveActive("Bonus")):toBe(false) -- optional objectives end with their chapter
	end)

	it("counts only gains made after a Gain objective starts, and never loses them", function()
		join()
		local progression = newProgression()
		progression:Start()
		progression:AddStat("Wood", 5) -- chapter 1: Gather isn't active yet
		progression:CompleteObjective("FindRocks")
		progression:CompleteObjective("Warm")
		expect(progression:GetChapter().Id):toBe("Embers")
		expect({ progression:GetProgress("Gather") }):toEqual({ 0, 3 })
		progression:AddStat("Wood", 2)
		expect(progression:SpendStat("Wood", 9)):toBe(true)
		expect(progression:GetStat("Wood")):toBe(0)
		expect({ progression:GetProgress("Gather") }):toEqual({ 2, 3 })
		progression:SetStat("Wood", 4)
		expect(progression:IsFinished()):toBe(true)
	end)

	it("waits for Advance when AutoAdvance is false", function()
		join()
		local progression = newProgression(ProgressDefinition.new({
			Chapters = {
				{ Id = "A", AutoAdvance = false, Objectives = { { Id = "X" } } },
				{ Id = "B", Objectives = { { Id = "Y" } } },
			},
		}))
		local log = record(progression)
		progression:Start()
		expect(progression:Advance()):toBe(false)
		progression:Progress("X")
		expect(progression:IsChapterComplete()):toBe(true)
		expect(progression:GetChapter().Id):toBe("A")
		expect(progression:CompleteObjective("X")):toBe(false)
		expect(progression:Advance()):toBe(true)
		expect(progression:GetChapter().Id):toBe("B")
		expect(names(log, { ChapterStarted = true, ChapterCompleted = true })):toEqual({
			"ChapterStarted A",
			"ChapterCompleted A",
			"ChapterStarted B",
		})
	end)

	it("jumps between chapters and starts their objectives over", function()
		join()
		local progression = newProgression()
		progression:Start()
		progression:Progress("FindRocks", 2)
		expect(progression:GoToChapter("Embers")):toBe(true)
		expect(progression:GetChapter().Id):toBe("Embers")
		expect(progression:GoToChapter(1)):toBe(true)
		expect(progression:IsObjectiveComplete("FindRocks")):toBe(false)
		expect({ progression:GetProgress("FindRocks") }):toEqual({ 0, 2 })
		expect(function()
			progression:GoToChapter("Nowhere")
		end):toThrow("unknown chapter")
	end)

	it("completes an empty chapter as soon as it starts", function()
		join()
		local progression = newProgression(ProgressDefinition.new({
			Chapters = { { Id = "Intro" }, { Id = "Main", Objectives = { { Id = "X" } } } },
		}))
		local log = record(progression)
		progression:Start()
		expect(names(log, { ChapterStarted = true, ChapterCompleted = true })):toEqual({
			"ChapterStarted Intro",
			"ChapterCompleted Intro",
			"ChapterStarted Main",
		})
	end)

	it("lets handlers change progression and keeps events in order", function()
		local player = join()
		local progression = newProgression()
		local log = record(progression)
		progression.ObjectiveCompleted:Connect(function(objective)
			if objective.Id == "FindRocks" then
				progression:AddStat("Heat", 10) -- the reward completes the next objective
			end
		end)
		progression:Start()
		table.clear(log)
		progression:Progress("FindRocks", 2, player)
		expect(
			names(
				log,
				{ ObjectiveCompleted = true, ChapterCompleted = true, ChapterStarted = true, StatChanged = true }
			)
		):toEqual({
			"ObjectiveCompleted FindRocks",
			"StatChanged Heat",
			"ObjectiveCompleted Warm",
			"ChapterCompleted Dark",
			"ChapterStarted Embers",
		})
	end)

	it("rejects misuse with clear errors", function()
		local player = join()
		local progression = newProgression()
		progression:Start()
		expect(function()
			progression:AddStat("Cold", 1)
		end):toThrow('unknown stat "Cold"')
		expect(function()
			progression:AddStat("Sparks", 1)
		end):toThrow("Player stat")
		expect(function()
			progression:Progress("Warm")
		end):toThrow("follows the stat Heat")
		expect(function()
			progression:AddStat("Heat", 0 / 0)
		end):toThrow("finite number")
		expect(function()
			progression:SetFlag("Choice", {})
		end):toThrow("flag values")
		expect(progression:GetStat("Sparks", player)):toBe(0)
	end)
end)

describe("stats", function()
	it("clamps to Min and Max and only spends what is there", function()
		join()
		local progression = newProgression()
		local log = record(progression)
		progression:Start()
		table.clear(log)
		expect(progression:AddStat("Heat", 250)):toBe(100)
		expect(progression:AddStat("Heat", -300)):toBe(0)
		expect(progression:SpendStat("Heat", 1)):toBe(false)
		expect(progression:AddStat("Heat", 0)):toBe(0)
		expect(names(log, { StatChanged = true })):toEqual({ "StatChanged Heat", "StatChanged Heat" })
		expect(log[1]):toEqual({ "StatChanged", "Heat", 100, 0 })
	end)

	it("keeps Player stats per player and credits Team stat gains", function()
		local alice = join("Alice", 1)
		local bob = join("Bob", 2)
		local progression = newProgression()
		progression:Start()
		progression:AddStat("Sparks", 2, alice)
		progression:AddStat("Sparks", 5, bob)
		expect(progression:GetStat("Sparks", alice)):toBe(2)
		expect(progression:GetStat("Sparks", bob)):toBe(5)
		progression:AddStat("Heat", 3, alice)
		progression:AddStat("Heat", 4, bob)
		progression:AddStat("Heat", 1, alice)
		progression:AddStat("Heat", 2)
		expect(progression:GetContributions("Heat")):toEqual({ [1] = 4, [2] = 4 })
	end)

	it("keeps a player's stats when they reconnect during the run", function()
		local player = join("Alice", 1)
		local progression = newProgression()
		progression:Start()
		progression:AddStat("Sparks", 2, player)
		progression:SetFlag("Chose", "Left", player)
		leave(player)
		local again = join("Alice", 1)
		expect(progression:GetStat("Sparks", again)):toBe(2)
		expect(progression:GetFlag("Chose", again)):toBe("Left")
	end)

	it("reaches milestones once per run, per player for Player stats", function()
		local alice = join("Alice", 1)
		local bob = join("Bob", 2)
		local progression = newProgression()
		local log = record(progression)
		progression:Start()
		progression:AddStat("Heat", 6)
		progression:AddStat("Heat", -6)
		progression:AddStat("Heat", 6)
		progression:AddStat("Sparks", 3, alice)
		progression:AddStat("Sparks", 1, bob)
		local reached = {}
		for _, entry in log do
			if entry[1] == "MilestoneReached" then
				table.insert(reached, `{entry[2]}:{entry[3] or "team"}`)
			end
		end
		expect(reached):toEqual({ "Smoke:team", "Striker:Alice" })
		expect(progression:HasMilestone("Smoke")):toBe(true)
		expect(progression:HasMilestone("Striker", alice)):toBe(true)
		expect(progression:HasMilestone("Striker", bob)):toBe(false)
		progression:Restart()
		expect(progression:HasMilestone("Smoke")):toBe(false)
		expect(progression:GetStat("Heat")):toBe(0)
		expect(progression:GetStat("Sparks", alice)):toBe(0)
	end)

	it("keeps flags for the team and for players until the next run", function()
		local player = join()
		local progression = newProgression()
		local log = record(progression)
		progression:Start()
		expect(progression:SetFlag("Door", true)):toBe(true)
		progression:SetFlag("Choice", "Stay", player)
		expect(progression:GetFlag("Door")):toBe(true)
		expect(progression:GetFlag("Choice", player)):toBe("Stay")
		expect(progression:GetFlag("Choice")):toBe(nil)
		expect(names(log, { FlagChanged = true })):toEqual({ "FlagChanged Door", "FlagChanged Choice" })
		progression:Restart()
		expect(progression:GetFlag("Door")):toBe(nil)
	end)
end)

describe("each player", function()
	local function eachStory()
		return ProgressDefinition.new({
			Stats = { Sparks = { Scope = "Player" } },
			Chapters = {
				{
					Id = "Practice",
					Objectives = {
						{ Id = "Strike", Stat = "Sparks", Target = 3, Scope = "Each" },
						{ Id = "Together", Stat = "Sparks", Target = 5 },
						{ Id = "Wave", Scope = "Each" },
					},
				},
				{ Id = "Next", Objectives = { { Id = "Later" } } },
			},
		})
	end

	it("waits for every present player on Each objectives and sums Player stats for Team ones", function()
		local alice = join("Alice", 1)
		local bob = join("Bob", 2)
		local progression = newProgression(eachStory())
		progression:Start()
		progression:AddStat("Sparks", 3, alice)
		expect(progression:IsObjectiveComplete("Strike")):toBe(false)
		expect({ progression:GetProgress("Strike", alice) }):toEqual({ 3, 3 })
		expect({ progression:GetProgress("Strike") }):toEqual({ 0, 3 })
		expect({ progression:GetProgress("Together") }):toEqual({ 3, 5 })
		progression:AddStat("Sparks", 2, bob)
		expect(progression:IsObjectiveComplete("Together")):toBe(true)
		expect(progression:IsObjectiveComplete("Strike")):toBe(false)
		progression:AddStat("Sparks", 1, bob)
		expect(progression:IsObjectiveComplete("Strike")):toBe(true)

		expect(function()
			progression:Progress("Wave")
		end):toThrow("pass the player")
		progression:Progress("Wave", 1, alice)
		expect(progression:IsObjectiveComplete("Wave")):toBe(false)
		leave(bob) -- the only player missing leaves: the rest are done
		expect(progression:IsObjectiveComplete("Wave")):toBe(true)
		expect(progression:GetChapter().Id):toBe("Next")
	end)

	it("doesn't complete Each objectives when nobody is present", function()
		local alice = join("Alice", 1)
		local progression = newProgression(eachStory())
		progression:Start()
		leave(alice)
		expect(progression:IsObjectiveComplete("Wave")):toBe(false)
		expect(progression:IsObjectiveComplete("Strike")):toBe(false)
	end)
end)

describe("with a Session", function()
	it("starts a fresh run each round and ignores changes between runs", function()
		local session = newSession()
		local progression = newProgression(nil, { Session = session })
		local started = {}
		progression.Started:Connect(function(run)
			table.insert(started, run)
			progression:SetStat("Heat", 2)
		end)
		progression:Start()
		session:Start()
		expect(progression:IsRunning()):toBe(false)
		local player = join()
		expect(session.State):toBe("Running")
		expect(started):toEqual({ 1 })
		expect(progression:GetStat("Heat")):toBe(2)
		progression:AddStat("Sparks", 2, player)

		session:Fail("Froze")
		expect(progression:IsRunning()):toBe(false)
		expect(progression:AddStat("Heat", 5)):toBe(2)
		expect(progression:SetFlag("Late", true)):toBe(false)

		session:Replay()
		expect(started):toEqual({ 1, 2 })
		expect(progression:GetChapter().Id):toBe("Dark")
		expect(progression:GetStat("Sparks", player)):toBe(0)
	end)

	it("completes the session when the last chapter finishes", function()
		local session = newSession()
		local progression = newProgression(nil, { Session = session })
		progression:Start()
		session:Start()
		join()
		local ended = {}
		session.Ended:Connect(function(state)
			table.insert(ended, state)
		end)
		progression:GoToChapter("Embers")
		progression:AddStat("Wood", 3)
		expect(ended):toEqual({ "Completed" })
	end)

	it("leaves completing the session to you when CompleteSession is false", function()
		local session = newSession()
		local progression = newProgression(nil, { Session = session, CompleteSession = false })
		progression:Start()
		session:Start()
		join()
		progression:GoToChapter("Embers")
		progression:AddStat("Wood", 3)
		expect(progression:IsFinished()):toBe(true)
		expect(session.State):toBe("Running")
	end)

	it("picks up a session that is already running", function()
		local session = newSession()
		session:Start()
		local player = join()
		local progression = newProgression(nil, { Session = session })
		progression:Start()
		expect(progression:IsRunning()):toBe(true)
		progression:AddStat("Sparks", 1, player)
		expect(progression:GetStat("Sparks", player)):toBe(1)
	end)
end)

describe("ProgressionClient", function()
	it("mirrors stats, the chapter and objectives", function()
		local alice = join("Alice", 1)
		local bob = join("Bob", 2)
		local progression = newProgression(ProgressDefinition.new({
			Stats = { Heat = {}, Sparks = { Scope = "Player" } },
			Chapters = {
				{
					Id = "Dark",
					Name = "The power is out",
					Objectives = {
						{ Id = "Strike", Text = "Make sparks", Stat = "Sparks", Target = 3, Scope = "Each" },
						{ Id = "Warm", Text = "Warm up", Stat = "Heat", Target = 10 },
					},
				},
			},
		}))
		progression:Start()
		local client = H.client(alice).require("ReplicatedStorage.NovaCoop.Client.ProgressionClient")
		local heat = {}
		client.ObserveStat("Heat", function(value)
			table.insert(heat, value)
		end)
		local sparks = {}
		client.ObserveStat("Sparks", function(value)
			table.insert(sparks, value)
		end)
		H.wait(0.3)
		progression:AddStat("Heat", 4, alice)
		progression:AddStat("Sparks", 2, alice)
		progression:AddStat("Sparks", 1, bob)
		H.wait(0.3)
		expect(heat):toEqual({ 0, 4 })
		expect(sparks):toEqual({ 0, 2 })
		expect(client.GetStat("Sparks", 2)):toBe(1)
		expect(client.GetChapter().Name):toBe("The power is out")
		local objectives = client.GetObjectives()
		expect(#objectives):toBe(2)
		expect(objectives[1].Text):toBe("Make sparks")
		expect(objectives[1].Mine):toBe(2)
		expect(objectives[1].Progress):toBe(1)
		expect(objectives[2].Progress):toBe(4)
		expect(objectives[2].Target):toBe(10)
		expect(client.GetContributions("Heat")):toEqual({ [1] = 4 })
	end)

	it("signals completions, milestones and chapters after the first update", function()
		local player = join("Alice", 1)
		local progression = newProgression()
		progression:Start()
		progression:Progress("FindRocks", 2) -- before the client is ready: not replayed
		local client = H.client(player).require("ReplicatedStorage.NovaCoop.Client.ProgressionClient")
		local events = {}
		client.ObjectiveCompleted:Connect(function(id)
			table.insert(events, `objective {id}`)
		end)
		client.MilestoneReached:Connect(function(id, userId)
			table.insert(events, `milestone {id} {userId or "team"}`)
		end)
		client.ChapterStarted:Connect(function(chapter)
			table.insert(events, `chapter {chapter.Id}`)
		end)
		client.ChapterCompleted:Connect(function(id)
			table.insert(events, `completed {id}`)
		end)
		client.Finished:Connect(function()
			table.insert(events, "finished")
		end)
		client.RunStarted:Connect(function(run)
			table.insert(events, `run {run}`)
		end)
		-- changes made together arrive in one update; their signals may come in any order
		local function step(change)
			table.clear(events)
			change()
			H.wait(0.3)
			local sorted = table.clone(events)
			table.sort(sorted)
			return sorted
		end
		expect(step(function() end)):toEqual({})
		expect(client.IsObjectiveComplete("FindRocks")):toBe(true)
		expect(step(function()
			progression:AddStat("Sparks", 3, player)
		end)):toEqual({ "milestone Striker 1" })
		expect(step(function()
			progression:AddStat("Heat", 10)
		end)):toEqual({ "chapter Embers", "completed Dark", "milestone Smoke team", "objective Warm" })
		expect(step(function()
			progression:AddStat("Wood", 3)
		end)):toEqual({ "completed Embers", "finished", "objective Gather" })
		expect(step(function()
			progression:Restart()
		end)):toEqual({ "chapter Dark", "run 2" })
		expect(client.IsObjectiveComplete("FindRocks")):toBe(false)
		expect(client.GetStat("Heat")):toBe(0)
	end)
end)
