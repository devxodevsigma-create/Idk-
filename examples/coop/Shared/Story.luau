--!strict
--[[
	An example run structure, loosely shaped like "Light a Fire": strike sparks, warm the
	room, get the fire going. Replace it with your own; both the server (Progression) and
	your UI (objective texts, chapter names) read this module.
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local ProgressDefinition = require(ReplicatedStorage:WaitForChild("NovaCoop"):WaitForChild("ProgressDefinition"))

return ProgressDefinition.new({
	Stats = {
		Heat = { Max = 100 }, -- the room's warmth, shared by the party
		Sparks = { Scope = "Player" }, -- each player's sparks, spent on upgrades
		StrikePower = { Scope = "Player", Default = 1, Max = 5 }, -- sparks per good strike
	},
	Chapters = {
		{
			Id = "Darkness",
			Name = "The power is out",
			Sequential = true,
			Objectives = {
				{ Id = "FindRocks", Text = "Find two rocks", Target = 2 },
				{
					Id = "FirstSparks",
					Text = "Strike some sparks",
					Stat = "Sparks",
					Mode = "Gain",
					Target = 10,
					Scope = "Each",
				},
			},
		},
		{
			Id = "Kindling",
			Name = "Something to burn",
			Objectives = {
				{ Id = "Warm", Text = "Warm the room", Stat = "Heat", Target = 40 },
				{
					Id = "Upgrade",
					Text = "Make a better striker",
					Stat = "StrikePower",
					Target = 2,
					Scope = "Each",
					Optional = true,
				},
			},
		},
		{
			Id = "Fire",
			Name = "Light the fire",
			AutoAdvance = false, -- the server plays the ending, then calls Advance
			Objectives = {
				{ Id = "Blaze", Text = "Get the fire roaring", Stat = "Heat", Target = 100 },
			},
		},
	},
	Milestones = {
		{ Id = "Smoke", Stat = "Heat", At = 10 },
		{ Id = "Flame", Stat = "Heat", At = 50 },
	},
})
