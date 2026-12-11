--!strict
--[[
	LobbyClient (client)

	Read-only lobby state for your UI and the commands a player can send. Every lobby in the
	server is visible to every player, so world displays (a SurfaceGui above each pad) and the
	party panel use the same data.

		LobbyClient.ObserveMyLobby(function(lobby)
			partyPanel.Visible = lobby ~= nil
			if lobby then
				sizePicker.Visible = LobbyClient.IsLeader() and lobby.State == "Configuring"
				countLabel.Text = `{#lobby.Members}/{lobby.Capacity or "?"}`
			end
		end)

		confirmButton.Activated:Connect(function()
			LobbyClient.Confirm(selectedSize)
		end)
		leaveButton.Activated:Connect(LobbyClient.Leave)

		LobbyClient.Notice:Connect(function(kind, detail)
			-- "Rejected"       detail: "Configuring" | "Full" | "Departing" | your CanJoin reason
			-- "Left"           detail: "Requested" | "LeftZone" | "Died" | "Closed"
			-- "Departing"      the party is being teleported (detail: party id)
			-- "TeleportFailed" detail: what went wrong; the player is back in the lobby area
			-- "Simulated"      Studio only: the party would have left now
		end)

	Countdowns: lobby.DepartAt is a server time; LobbyClient.TimeLeft(lobby) converts it.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage:WaitForChild("NovaKit")
local Net = require(NovaKit:WaitForChild("Net"))
local ReplicatedState = require(NovaKit:WaitForChild("Client"):WaitForChild("ReplicatedState"))
local Signal = require(NovaKit:WaitForChild("Packages"):WaitForChild("Signal"))

export type LobbyState = "Idle" | "Configuring" | "Open" | "Departing"

export type LobbyInfo = {
	Id: string,
	State: LobbyState,
	Leader: number?, -- user id
	Members: { number }, -- user ids, in joining order
	Capacity: number?, -- confirmed party size
	MinCapacity: number,
	MaxCapacity: number,
	DepartAt: number?, -- server time of departure
}

export type Connection = ReplicatedState.Connection

local COMMAND_REMOTE = "NovaCoopLobby"
local NOTICE_REMOTE = "NovaCoopLobbyNotice"
local CHANNEL = "NovaCoopLobby"

local localPlayer = Players.LocalPlayer
local state = ReplicatedState.get(CHANNEL)

local LobbyClient = {}

--[=[ Server messages for this player: (kind, detail). See the header for the kinds. ]=]
LobbyClient.Notice = Signal.new() :: Signal.Signal<string, string?>

task.spawn(function()
	Net.Event(NOTICE_REMOTE).OnClientEvent:Connect(function(kind: string, detail: string?)
		LobbyClient.Notice:Fire(kind, detail)
	end)
end)

local function send(command: string, argument: number?)
	task.spawn(function()
		Net.Event(COMMAND_REMOTE):FireServer(command, argument)
	end)
end

local function findMine(lobbies: any): LobbyInfo?
	if type(lobbies) ~= "table" then
		return nil
	end
	local userId = localPlayer.UserId
	for _, lobby in lobbies do
		if table.find(lobby.Members, userId) then
			return lobby
		end
	end
	return nil
end

--[=[ True once the first lobby snapshot has arrived. ]=]
function LobbyClient.IsReady(): boolean
	return state:IsReady()
end

--[=[ Every lobby by id (frozen tables), or an empty table before data arrives. ]=]
function LobbyClient.GetLobbies(): { [string]: LobbyInfo }
	return state:Get("Lobbies") or {}
end

function LobbyClient.GetLobby(id: string): LobbyInfo?
	return state:Get({ "Lobbies", id })
end

--[=[ The lobby this player is in, if any. ]=]
function LobbyClient.GetMyLobby(): LobbyInfo?
	return findMine(state:Get("Lobbies"))
end

--[=[ True when this player leads their lobby. ]=]
function LobbyClient.IsLeader(): boolean
	local lobby = LobbyClient.GetMyLobby()
	return lobby ~= nil and lobby.Leader == localPlayer.UserId
end

--[=[ Seconds until the lobby departs (never negative), or nil if no countdown is running. ]=]
function LobbyClient.TimeLeft(lobby: LobbyInfo): number?
	local departAt = lobby.DepartAt
	if departAt == nil then
		return nil
	end
	return math.max(departAt - Workspace:GetServerTimeNow(), 0)
end

--[=[
	Calls `callback(lobby)` with lobby `id` now (once data is ready) and whenever it changes.
	`lobby` is nil if it doesn't exist (any more).
]=]
function LobbyClient.ObserveLobby(id: string, callback: (lobby: LobbyInfo?) -> ()): Connection
	return state:Observe({ "Lobbies", id }, function(lobby)
		callback(lobby)
	end)
end

--[=[
	Calls `callback(lobby)` with the lobby this player is in (nil when in none) now and
	whenever it, or which lobby they are in, changes.
]=]
function LobbyClient.ObserveMyLobby(callback: (lobby: LobbyInfo?) -> ()): Connection
	local last: LobbyInfo? = nil
	local first = true
	return state:Observe("Lobbies", function(lobbies)
		local mine = findMine(lobbies)
		-- Unchanged lobbies keep their table identity, so this only fires on real changes.
		if first or mine ~= last then
			first = false
			last = mine
			callback(mine)
		end
	end)
end

--[=[ Leader only: confirm the party size (MinCapacity..MaxCapacity). ]=]
function LobbyClient.Confirm(capacity: number)
	send("Confirm", capacity)
end

--[=[ Leave the current lobby. ]=]
function LobbyClient.Leave()
	send("Leave")
end

--[=[ Leader only, if the server allows it (AllowLeaderStart): depart now. ]=]
function LobbyClient.Start()
	send("Start")
end

--[=[ Leader only: hand leadership to another member. ]=]
function LobbyClient.TransferLeader(userId: number)
	send("Transfer", userId)
end

return LobbyClient
