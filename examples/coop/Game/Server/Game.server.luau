--!strict
--[[
	Game place, server: a whole run wired together. The party arrives from the lobby, plays
	through the Story chapters with four kinds of interaction, sees an ending, then plays
	again or goes back.

	Your map provides tagged instances (Studio's Tag editor), any parts or models:
	  "LooseRock"   rocks to pick up (each one is removed when picked up)
	  "Flint"       where sparks are struck (a timing interaction)
	  "Fireplace"   hold to blow on the embers
	  "Branch"      everyone mashes together to snap it into firewood
	  "Workbench"   spend sparks on a better striker
]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

local NovaCoopServer = ServerScriptService:WaitForChild("NovaCoopServer")
local Interaction = require(NovaCoopServer:WaitForChild("Interaction"))
local Progression = require(NovaCoopServer:WaitForChild("Progression"))
local Session = require(NovaCoopServer:WaitForChild("Session"))

local Story = require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Story"))

local LOBBY_PLACE_ID = 0 -- your lobby place's id
local UPGRADE_COST = 25

local session = Session.new({
	LobbyPlaceId = LOBBY_PLACE_ID,
	ReplayRule = "Everyone", -- everyone must vote to play again
	AutoReturnAfter = 90, -- unless they leave or replay first
})

-- The ending is ours to finish (CompleteSession = false), so it can carry a result.
local progression = Progression.new(Story, { Session = session, CompleteSession = false })

-- Interactions --------------------------------------------------------------------------------

local pickUp = Interaction.new({ Id = "PickUp", ActionText = "Pick up", ObjectText = "Rock" })
pickUp:AttachTag("LooseRock")
pickUp.Triggered:Connect(function(player, target)
	if progression:Progress("FindRocks", 1, player) then
		target:Destroy() -- detaches it too
	end
end)

local strike = Interaction.new({
	Id = "Strike",
	Kind = "Timing",
	ActionText = "Strike",
	Period = 1.2, -- the marker sweeps there and back every 1.2 s
	Window = 0.3,
	Perfect = 0.08,
	CanInteract = function()
		if not progression:IsObjectiveComplete("FindRocks") then
			return false, "NeedRocks"
		end
		return true, nil
	end,
})
strike:AttachTag("Flint")
strike.Triggered:Connect(function(player, _target, result)
	local power = progression:GetStat("StrikePower", player)
	local sparks = if result.Grade == "Perfect" then power * 3 else power
	progression:AddStat("Sparks", sparks, player)
	progression:AddStat("Heat", 1, player)
end)

local blow = Interaction.new({
	Id = "Blow",
	Kind = "Hold",
	Duration = 2,
	ActionText = "Blow on the embers",
	Cooldown = 1,
})
blow:AttachTag("Fireplace")
blow.Triggered:Connect(function(player)
	progression:AddStat("Heat", 4, player)
end)

local snap = Interaction.new({
	Id = "Snap",
	Kind = "Repeat",
	Shared = true, -- the whole party fills one counter
	Presses = 12,
	ResetAfter = 2,
	TargetCooldown = 5,
	ActionText = "Snap",
	ObjectText = "Branch",
})
snap:AttachTag("Branch")
snap.Triggered:Connect(function(player, _target, result)
	-- everyone who helped shares the credit
	local players: { Player } = result.Players or { player }
	for _, helper in players do
		progression:AddStat("Heat", math.ceil(12 / #players), helper)
	end
end)

local upgrade = Interaction.new({
	Id = "Upgrade",
	ActionText = `Better striker ({UPGRADE_COST} sparks)`,
	Cooldown = 0.5,
})
upgrade:AttachTag("Workbench")
upgrade.Triggered:Connect(function(player)
	if progression:GetStat("StrikePower", player) >= 5 then
		return
	end
	if progression:SpendStat("Sparks", UPGRADE_COST, player) then
		progression:AddStat("StrikePower", 1, player)
	end
end)

-- Interactions only work while a run is on.
local interactions = { pickUp, strike, blow, snap, upgrade }
local function setInteractionsEnabled(enabled: boolean)
	for _, interaction in interactions do
		interaction:SetEnabled(enabled)
	end
end
setInteractionsEnabled(false)
session.StateChanged:Connect(function(state)
	setInteractionsEnabled(state == "Running")
end)

-- Story --------------------------------------------------------------------------------------

progression.ChapterStarted:Connect(function(chapter)
	print(`[Game] Chapter {chapter.Index}: {chapter.Name or chapter.Id}`)
	-- open doors, change the lighting, play a cutscene (Phase 2) here
end)

progression.MilestoneReached:Connect(function(milestone)
	print(`[Game] Milestone {milestone.Id}`)
end)

progression.ChapterCompleted:Connect(function(chapter)
	if chapter.Id == "Fire" then
		-- The last chapter waits for us (AutoAdvance = false): play the ending, then finish.
		task.wait(3)
		progression:Advance()
	end
end)

progression.Finished:Connect(function()
	local helpers = 0
	for _ in progression:GetContributions("Heat") do
		helpers += 1
	end
	session:Complete({ Ending = "Warm", Helpers = helpers })
end)

session.Ended:Connect(function(state, result)
	print(`[Game] Run ended: {state}`, result)
end)

progression:Start()
session:Start()
