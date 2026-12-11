--!strict
--[[
	Game place, client: connects Session, Progression and Interaction to a HUD you build.
	The names are only what this example looks for; rename them to match your UI.

	StarterGui.Hud (ScreenGui)
	  Waiting     (TextLabel)  shown while the party arrives
	  Chapter     (TextLabel)
	  Objectives  (Frame with a UIListLayout)
	    Template  (TextLabel, Visible = false)  cloned once per objective
	  Heat        (Frame) > Fill (Frame)        width follows Heat (0-100)
	  Sparks      (TextLabel)
	  Mash        (Frame, hidden) > Fill (Frame)  the shared "Snap" counter
	  Timing      (Frame, hidden) > Zone (Frame), Marker (Frame)  the strike bar
	  End         (Frame, hidden) > Title (TextLabel), Replay (TextButton), Lobby (TextButton)
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Client = ReplicatedStorage:WaitForChild("NovaCoop"):WaitForChild("Client")
local InteractionClient = require(Client:WaitForChild("InteractionClient"))
local ProgressionClient = require(Client:WaitForChild("ProgressionClient"))
local SessionClient = require(Client:WaitForChild("SessionClient"))

local hud = Players.LocalPlayer:WaitForChild("PlayerGui"):WaitForChild("Hud")
local waiting = hud:WaitForChild("Waiting") :: TextLabel
local chapterLabel = hud:WaitForChild("Chapter") :: TextLabel
local objectiveList = hud:WaitForChild("Objectives") :: Frame
local template = objectiveList:WaitForChild("Template") :: TextLabel
local heatFill = hud:WaitForChild("Heat"):WaitForChild("Fill") :: Frame
local sparksLabel = hud:WaitForChild("Sparks") :: TextLabel
local mash = hud:WaitForChild("Mash") :: Frame
local mashFill = mash:WaitForChild("Fill") :: Frame
local timing = hud:WaitForChild("Timing") :: Frame
local timingZone = timing:WaitForChild("Zone") :: Frame
local timingMarker = timing:WaitForChild("Marker") :: Frame
local endScreen = hud:WaitForChild("End") :: Frame
local endTitle = endScreen:WaitForChild("Title") :: TextLabel
local replayButton = endScreen:WaitForChild("Replay") :: TextButton
local lobbyButton = endScreen:WaitForChild("Lobby") :: TextButton

-- Session: waiting screen and end screen -----------------------------------------------------

SessionClient.Observe("State", function(state)
	waiting.Visible = state == "Waiting"
	endScreen.Visible = state == "Completed" or state == "Failed"
	if state == "Completed" then
		local result = SessionClient.Get("Result")
		endTitle.Text = if result and result.Ending == "Warm" then "The fire is roaring" else "Well done"
	elseif state == "Failed" then
		endTitle.Text = "The fire went out"
	end
end)

SessionClient.Observe("ReplayVotes", function()
	replayButton.Text = if SessionClient.HasVoted() then "Waiting for the others" else "Play again"
end)

replayButton.Activated:Connect(SessionClient.VoteReplay)
lobbyButton.Activated:Connect(SessionClient.ReturnToLobby)

-- Progression: chapter, objectives, stats ----------------------------------------------------

ProgressionClient.ObserveChapter(function(chapter)
	chapterLabel.Text = if chapter then chapter.Name or chapter.Id else ""
end)

ProgressionClient.ObserveObjectives(function(objectives)
	for _, child in objectiveList:GetChildren() do
		if child:IsA("TextLabel") and child ~= template then
			child:Destroy()
		end
	end
	for _, objective in objectives do
		if not objective.Active and not objective.Done then
			continue -- not started yet (a Sequential chapter)
		end
		local progress = objective.Mine or objective.Progress -- "Each" objectives: my own progress
		local line = template:Clone()
		line.Name = objective.Id
		line.LayoutOrder = objective.Order
		line.Text = if objective.Done
			then `✓ {objective.Text or objective.Id}`
			else `{objective.Text or objective.Id} ({math.floor(progress)}/{objective.Target})`
		line.Visible = true
		line.Parent = objectiveList
	end
end)

ProgressionClient.ObserveStat("Heat", function(heat)
	heatFill.Size = UDim2.fromScale(math.clamp((heat or 0) / 100, 0, 1), 1)
end)

ProgressionClient.ObserveStat("Sparks", function(sparks)
	sparksLabel.Text = `{sparks or 0} sparks`
end)

ProgressionClient.ObjectiveCompleted:Connect(function(_id)
	-- play a sound or a small effect here
end)

-- Interactions: the shared mash bar and the timing bar -----------------------------------------

InteractionClient.Progressed:Connect(function(id, _target, fraction)
	if id == "Snap" then
		mash.Visible = true
		mashFill.Size = UDim2.fromScale(fraction, 1)
	end
end)

local function hideMash(id: string)
	if id == "Snap" then
		mash.Visible = false
	end
end
InteractionClient.Completed:Connect(hideMash)
InteractionClient.Cancelled:Connect(hideMash)

InteractionClient.TimingStarted:Connect(function(round)
	timingZone.Position = UDim2.fromScale(round.WindowCenter - round.Window / 2, 0)
	timingZone.Size = UDim2.fromScale(round.Window, 1)
	timing.Visible = true
	local connection: RBXScriptConnection
	connection = RunService.RenderStepped:Connect(function()
		if not round.Active then
			connection:Disconnect()
			timing.Visible = false
			return
		end
		timingMarker.Position = UDim2.fromScale(round:GetPosition(), 0.5)
	end)
	-- The player presses the Strike prompt again to strike: InteractionClient sends it.
end)

InteractionClient.Rejected:Connect(function(id, _target, reason)
	if id == "Strike" and reason == "NeedRocks" then
		print("Find two rocks first") -- show it in your UI
	end
end)
