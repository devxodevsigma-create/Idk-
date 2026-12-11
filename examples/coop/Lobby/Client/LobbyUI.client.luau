--!strict
--[[
	Lobby place, client: connects LobbyClient to a party panel you build. The names below
	are only what this example looks for; rename them to match your UI.

	StarterGui.LobbyGui (ScreenGui)
	  Party (Frame, hidden until the player is in a lobby)
	    Status   (TextLabel)   "Choose a party size", "2/4 - leaving in 12"...
	    Sizes    (Frame)       TextButtons named "1" to "6" (leader picks one)
	    Confirm  (TextButton)
	    Leave    (TextButton)
	  Notice (TextLabel, hidden)  short messages: refused, teleport failed...

	No UI yet? In a Studio play test, switch the command bar to the client and run
	require(game.ReplicatedStorage.NovaCoop.Client.LobbyClient).Confirm(2)
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LobbyClient =
	require(ReplicatedStorage:WaitForChild("NovaCoop"):WaitForChild("Client"):WaitForChild("LobbyClient"))

local gui = Players.LocalPlayer:WaitForChild("PlayerGui"):WaitForChild("LobbyGui")
local party = gui:WaitForChild("Party") :: Frame
local status = party:WaitForChild("Status") :: TextLabel
local sizes = party:WaitForChild("Sizes") :: Frame
local confirm = party:WaitForChild("Confirm") :: TextButton
local leave = party:WaitForChild("Leave") :: TextButton
local notice = gui:WaitForChild("Notice") :: TextLabel

-- Why a player couldn't join (the detail of a "Rejected" notice).
local REFUSALS = {
	Configuring = "The leader is still choosing the party size",
	Full = "That party is full",
	Departing = "That party is already leaving",
}

local function noticeText(kind: string, detail: string?): string?
	if kind == "Rejected" then
		return REFUSALS[detail or ""] or "You can't join that party" -- or your CanJoin reason
	elseif kind == "TeleportFailed" then
		return "We couldn't start the game. Please try again."
	elseif kind == "Simulated" then
		return "Studio can't teleport: the party would be in the game now"
	end
	return nil -- "Left" and "Departing" need no message here
end

local selected = 2

local function render(lobby: LobbyClient.LobbyInfo?)
	party.Visible = lobby ~= nil
	if lobby == nil then
		return
	end
	local choosing = LobbyClient.IsLeader() and lobby.State == "Configuring"
	sizes.Visible = choosing
	confirm.Visible = choosing
	if lobby.State == "Configuring" then
		status.Text = if choosing then "Choose a party size" else "Waiting for the leader"
		return
	end
	local count = `{#lobby.Members}/{lobby.Capacity or "?"}`
	local left = LobbyClient.TimeLeft(lobby)
	status.Text = if lobby.State == "Departing"
		then `{count} - leaving now`
		elseif left then `{count} - leaving in {math.ceil(left)}`
		else count
end

for _, button in sizes:GetChildren() do
	local size = tonumber(button.Name)
	if button:IsA("TextButton") and size then
		button.Activated:Connect(function()
			selected = size
		end)
	end
end

confirm.Activated:Connect(function()
	LobbyClient.Confirm(selected)
end)
leave.Activated:Connect(LobbyClient.Leave)

LobbyClient.ObserveMyLobby(render)

-- The countdown text changes every second without any server update.
local lastSecond = -1
RunService.Heartbeat:Connect(function()
	local lobby = LobbyClient.GetMyLobby()
	local left = lobby and LobbyClient.TimeLeft(lobby)
	local second = if left then math.ceil(left) else -1
	if second ~= lastSecond then
		lastSecond = second
		render(lobby)
	end
end)

LobbyClient.Notice:Connect(function(kind: string, detail: string?)
	local text = noticeText(kind, detail)
	if text == nil then
		return
	end
	notice.Text = text
	notice.Visible = true
	task.delay(3, function()
		if notice.Text == text then
			notice.Visible = false
		end
	end)
end)
