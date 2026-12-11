--!strict
--[[
	ProgressDefinition (shared)

	The structure of a run: stats, chapters made of objectives, and milestones. Write it once
	in a ModuleScript that both sides require; Progression (server) runs it and your UI reads
	objective text and chapter names from it. Mistakes (unknown stat, duplicate id...) raise a
	clear error when the module loads, not halfway through a playtest.

		-- ReplicatedStorage/Shared/Story.luau
		return ProgressDefinition.new({
			Stats = {
				Heat = { Scope = "Team", Max = 1000 },   -- shared by the party
				Sparks = { Scope = "Player" },           -- each player has their own
			},
			Chapters = {
				{
					Id = "Darkness",
					Name = "The power is out",
					Sequential = true,          -- one objective at a time, in order
					Objectives = {
						{ Id = "FindRocks", Text = "Find two rocks", Target = 2 },
						{ Id = "Strike", Text = "Make sparks", Stat = "Sparks", Mode = "Gain", Target = 20, Scope = "Each" },
						{ Id = "Warm", Text = "Warm the room", Stat = "Heat", Target = 100 },
					},
				},
				{ Id = "Embers", Objectives = { ... } },
			},
			Milestones = {
				{ Id = "Smoke", Stat = "Heat", At = 10 },
				{ Id = "Flame", Stat = "Heat", At = 100 },
			},
		})

	Stats
	  Scope    "Team" (one value for the party, default) or "Player" (one per player)
	  Default  starting value (default 0); Min (default 0) and Max (default no limit) clamp it

	Objectives (ids are unique across all chapters)
	  Target    amount needed (default 1)
	  Stat      tie progress to a stat; without it, progress comes from Progression:Progress
	  Mode      with Stat: "Reach" (default) the stat's current value counts;
	            "Gain" only what is added after the objective starts counts
	  Scope     "Team" (default) one shared progress. With a Player stat it is the sum over
	            the party (Reach) or everything anyone gains (Gain).
	            "Each" every present player must reach Target on their own (needs a Player
	            stat or manual progress with a player)
	  Optional  doesn't block the chapter; always active (also in Sequential chapters)
	  Text, Data  anything for your UI and scripts

	Chapters
	  Sequential   required objectives start one after another (default false: all at once)
	  AutoAdvance  start the next chapter as soon as this one is complete (default true);
	               false waits for Progression:Advance(), e.g. after a cutscene
	  A chapter with no objectives is complete as soon as it starts.

	Milestones fire once per run when a stat first reaches At. For a Player stat they fire
	per player.
]]

export type StatScope = "Team" | "Player"
export type ObjectiveMode = "Reach" | "Gain"
export type ObjectiveScope = "Team" | "Each"

export type Stat = {
	Name: string,
	Scope: StatScope,
	Default: number,
	Min: number,
	Max: number,
}

export type Objective = {
	Id: string,
	Text: string?,
	Target: number,
	Stat: string?,
	Mode: ObjectiveMode,
	Scope: ObjectiveScope,
	Optional: boolean,
	Data: { [string]: any }?,
	Chapter: string, -- id of the chapter it belongs to
	Index: number, -- position within its chapter
}

export type Chapter = {
	Id: string,
	Name: string?,
	Index: number,
	Objectives: { Objective },
	Sequential: boolean,
	AutoAdvance: boolean,
	Data: { [string]: any }?,
}

export type Milestone = {
	Id: string,
	Stat: string,
	At: number,
	Data: { [string]: any }?,
}

-- Input types. Scope and Mode are plain strings here so a definition written in strict mode
-- type-checks (Luau widens string literals inside nested arrays); new() validates them.
export type StatSpec = { Scope: string?, Default: number?, Min: number?, Max: number? }
export type ObjectiveSpec = {
	Id: string,
	Text: string?,
	Target: number?,
	Stat: string?,
	Mode: string?, -- ObjectiveMode
	Scope: string?, -- ObjectiveScope
	Optional: boolean?,
	Data: { [string]: any }?,
}
export type ChapterSpec = {
	Id: string,
	Name: string?,
	Objectives: { ObjectiveSpec }?,
	Sequential: boolean?,
	AutoAdvance: boolean?,
	Data: { [string]: any }?,
}
export type MilestoneSpec = { Id: string, Stat: string, At: number, Data: { [string]: any }? }
export type Spec = {
	Stats: { [string]: StatSpec }?,
	Chapters: { ChapterSpec },
	Milestones: { MilestoneSpec }?,
}

local ProgressDefinition = {}
ProgressDefinition.__index = ProgressDefinition

type Fields = {
	Stats: { [string]: Stat },
	Chapters: { Chapter },
	Milestones: { Milestone },
	_objectives: { [string]: Objective },
	_chapters: { [string]: Chapter },
	_milestones: { [string]: Milestone },
}

export type Definition = typeof(setmetatable({} :: Fields, ProgressDefinition))

local function fail(where: string, message: string): never
	error(`[NovaCoop.ProgressDefinition] {where}: {message}`, 0)
end

local function isNumber(value: any): boolean
	return type(value) == "number" and value == value
end

local function checkId(where: string, value: any): string
	if type(value) ~= "string" or value == "" or #value > 64 then
		fail(where, "Id must be a non-empty string of at most 64 characters")
	end
	return value
end

local function checkData(where: string, value: any): { [string]: any }?
	if value ~= nil and type(value) ~= "table" then
		fail(where, "Data must be a table")
	end
	return value
end

local function deepFreeze(value: any)
	if type(value) == "table" and not table.isfrozen(value) then
		for _, child in value do
			deepFreeze(child)
		end
		table.freeze(value)
	end
end

--[=[ Validates `spec` and returns the frozen definition. Errors name the offending entry. ]=]
function ProgressDefinition.new(spec: Spec): Definition
	if type(spec) ~= "table" then
		fail("definition", "expected a table")
	end

	local stats: { [string]: Stat } = {}
	local statSpecs: { [string]: StatSpec } = spec.Stats or {}
	for name, statSpec in statSpecs do
		local where = `Stats.{tostring(name)}`
		if type(name) ~= "string" or name == "" then
			fail(where, "stat names must be non-empty strings")
		end
		if type(statSpec) ~= "table" then
			fail(where, "expected a table")
		end
		local scope = statSpec.Scope or "Team"
		if scope ~= "Team" and scope ~= "Player" then
			fail(where, `Scope must be "Team" or "Player", got {tostring(scope)}`)
		end
		local min = statSpec.Min or 0
		local max = statSpec.Max or math.huge
		local default = statSpec.Default or math.max(0, min)
		if not isNumber(min) or not isNumber(max) or not isNumber(default) then
			fail(where, "Min, Max and Default must be numbers")
		end
		if min > max then
			fail(where, "Min is greater than Max")
		end
		if default < min or default > max then
			fail(where, "Default is outside Min..Max")
		end
		stats[name] = { Name = name, Scope = scope :: StatScope, Default = default, Min = min, Max = max }
	end

	local chapterSpecs = spec.Chapters
	if type(chapterSpecs) ~= "table" or #chapterSpecs == 0 then
		fail("Chapters", "at least one chapter is required")
	end

	local chapters: { Chapter } = {}
	local chapterIndex: { [string]: Chapter } = {}
	local objectiveIndex: { [string]: Objective } = {}
	for index, chapterSpec in chapterSpecs do
		local where = `Chapters[{index}]`
		if type(chapterSpec) ~= "table" then
			fail(where, "expected a table")
		end
		local id = checkId(where, chapterSpec.Id)
		where = `Chapters[{index}] ({id})`
		if chapterIndex[id] then
			fail(where, "duplicate chapter Id")
		end
		local objectiveSpecs: { ObjectiveSpec } = chapterSpec.Objectives or {}
		if type(objectiveSpecs) ~= "table" then
			fail(where, "Objectives must be an array")
		end

		local objectives: { Objective } = {}
		for objectiveIndexInChapter, objectiveSpec in objectiveSpecs do
			local objectiveWhere = `{where}.Objectives[{objectiveIndexInChapter}]`
			if type(objectiveSpec) ~= "table" then
				fail(objectiveWhere, "expected a table")
			end
			local objectiveId = checkId(objectiveWhere, objectiveSpec.Id)
			objectiveWhere = `{objectiveWhere} ({objectiveId})`
			if objectiveIndex[objectiveId] then
				fail(objectiveWhere, "duplicate objective Id (ids are unique across all chapters)")
			end
			local target = objectiveSpec.Target or 1
			if not isNumber(target) or target <= 0 or target == math.huge then
				fail(objectiveWhere, "Target must be a positive number")
			end
			local statName = objectiveSpec.Stat
			local stat: Stat? = nil
			if statName ~= nil then
				stat = stats[statName]
				if stat == nil then
					fail(objectiveWhere, `unknown stat "{tostring(statName)}"`)
				end
			end
			local mode = objectiveSpec.Mode or "Reach"
			if mode ~= "Reach" and mode ~= "Gain" then
				fail(objectiveWhere, `Mode must be "Reach" or "Gain", got {tostring(mode)}`)
			end
			if objectiveSpec.Mode ~= nil and stat == nil then
				fail(objectiveWhere, "Mode needs a Stat")
			end
			local scope = objectiveSpec.Scope or "Team"
			if scope ~= "Team" and scope ~= "Each" then
				fail(objectiveWhere, `Scope must be "Team" or "Each", got {tostring(scope)}`)
			end
			if scope == "Each" and stat and stat.Scope ~= "Player" then
				fail(objectiveWhere, `Scope "Each" needs a Player stat; {stat.Name} is a Team stat`)
			end
			if objectiveSpec.Text ~= nil and type(objectiveSpec.Text) ~= "string" then
				fail(objectiveWhere, "Text must be a string")
			end
			local objective: Objective = {
				Id = objectiveId,
				Text = objectiveSpec.Text,
				Target = target,
				Stat = statName,
				Mode = mode :: ObjectiveMode,
				Scope = scope :: ObjectiveScope,
				Optional = objectiveSpec.Optional == true,
				Data = checkData(objectiveWhere, objectiveSpec.Data),
				Chapter = id,
				Index = objectiveIndexInChapter,
			}
			table.insert(objectives, objective)
			objectiveIndex[objectiveId] = objective
		end

		if chapterSpec.Name ~= nil and type(chapterSpec.Name) ~= "string" then
			fail(where, "Name must be a string")
		end
		local chapter: Chapter = {
			Id = id,
			Name = chapterSpec.Name,
			Index = index,
			Objectives = objectives,
			Sequential = chapterSpec.Sequential == true,
			AutoAdvance = chapterSpec.AutoAdvance ~= false,
			Data = checkData(where, chapterSpec.Data),
		}
		table.insert(chapters, chapter)
		chapterIndex[id] = chapter
	end

	local milestones: { Milestone } = {}
	local milestoneIndex: { [string]: Milestone } = {}
	local milestoneSpecs: { MilestoneSpec } = spec.Milestones or {}
	for index, milestoneSpec in milestoneSpecs do
		local where = `Milestones[{index}]`
		if type(milestoneSpec) ~= "table" then
			fail(where, "expected a table")
		end
		local id = checkId(where, milestoneSpec.Id)
		where = `Milestones[{index}] ({id})`
		if milestoneIndex[id] then
			fail(where, "duplicate milestone Id")
		end
		if stats[milestoneSpec.Stat] == nil then
			fail(where, `unknown stat "{tostring(milestoneSpec.Stat)}"`)
		end
		if not isNumber(milestoneSpec.At) then
			fail(where, "At must be a number")
		end
		local milestone: Milestone = {
			Id = id,
			Stat = milestoneSpec.Stat,
			At = milestoneSpec.At,
			Data = checkData(where, milestoneSpec.Data),
		}
		table.insert(milestones, milestone)
		milestoneIndex[id] = milestone
	end

	local self = setmetatable(
		{
			Stats = stats,
			Chapters = chapters,
			Milestones = milestones,
			_objectives = objectiveIndex,
			_chapters = chapterIndex,
			_milestones = milestoneIndex,
		} :: Fields,
		ProgressDefinition
	)
	deepFreeze(self)
	return self
end

--[=[ True for a value made by ProgressDefinition.new. ]=]
function ProgressDefinition.is(value: any): boolean
	return type(value) == "table" and getmetatable(value) == ProgressDefinition
end

--[=[ A chapter by id or by position (1 = first). ]=]
function ProgressDefinition.GetChapter(self: Definition, idOrIndex: string | number): Chapter?
	if type(idOrIndex) == "number" then
		return self.Chapters[idOrIndex]
	end
	return self._chapters[idOrIndex]
end

function ProgressDefinition.GetObjective(self: Definition, id: string): Objective?
	return self._objectives[id]
end

function ProgressDefinition.GetStat(self: Definition, name: string): Stat?
	return self.Stats[name]
end

function ProgressDefinition.GetMilestone(self: Definition, id: string): Milestone?
	return self._milestones[id]
end

return ProgressDefinition
