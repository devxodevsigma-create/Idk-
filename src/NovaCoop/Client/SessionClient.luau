--!strict
--[[
	SessionClient (client)

	Read-only session state for your UI (waiting screen, party list, end screen) and the two
	choices a player makes when a run ends.

		SessionClient.Observe("State", function(state)
			waitingScreen.Visible = state == "Waiting"
			endScreen.Visible = state == "Completed" or state == "Failed"
		end)

		SessionClient.ObserveMembers(function(members)
			-- members: array of { UserId, Name, Status, Order } sorted by arrival
		end)

		playAgainButton.Activated:Connect(SessionClient.VoteReplay)
		lobbyButton.Activated:Connect(SessionClient.ReturnToLobby)

	Paths you can Get/Observe: "State", "Round", "Leader" (user id), "Members", "PartyId",
	"StartBy" (server time the wait ends at the latest), "BeganAt", "EndedAt", "Result"
	(what the server passed to Complete, or { Reason } for Fail), "ReplayVotes"
	({ [tostring(userId)] = true }), "ReplayRule", "ReturnAt" (server time of the automatic
	return to the lobby).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage:WaitForChild("NovaKit")
local Net = require(NovaKit:WaitForChild("Net"))
local Path = require(NovaKit:WaitForChild("Path"))
local ReplicatedState = require(NovaKit:WaitForChild("Client"):WaitForChild("ReplicatedState"))
local Signal = require(NovaKit:WaitForChild("Packages"):WaitForChild("Signal"))

export type MemberInfo = {
	UserId: number,
	Name: string?, -- display name while present
	Status: "Expected" | "Present" | "Left",
	Order: number,
}

export type Connection = ReplicatedState.Connection

local COMMAND_REMOTE = "NovaCoopSession"
local NOTICE_REMOTE = "NovaCoopSessionNotice"
local CHANNEL = "NovaCoopSession"

local localPlayer = Players.LocalPlayer
local state = ReplicatedState.get(CHANNEL)

local SessionClient = {}

--[=[ The underlying ReplicatedState, for anything not wrapped here. ]=]
SessionClient.State = state

--[=[ Server messages: (kind, detail). "Simulated" (Studio return), "ReturnFailed". ]=]
SessionClient.Notice = Signal.new() :: Signal.Signal<string, string?>

task.spawn(function()
	Net.Event(NOTICE_REMOTE).OnClientEvent:Connect(function(kind: string, detail: string?)
		SessionClient.Notice:Fire(kind, detail)
	end)
end)

local function sortedMembers(members: any): { MemberInfo }
	local list: { MemberInfo } = {}
	if type(members) == "table" then
		for _, member in members do
			table.insert(list, member)
		end
	end
	table.sort(list, function(a, b)
		return a.Order < b.Order
	end)
	return list
end

function SessionClient.IsReady(): boolean
	return state:IsReady()
end

--[=[ Value at `path` (see the header), or nil before data arrives. ]=]
function SessionClient.Get(path: Path.Path): any
	return state:Get(path)
end

--[=[ Calls `callback(value, oldValue)` now (once ready) and whenever the value changes. ]=]
function SessionClient.Observe(path: Path.Path, callback: (value: any, oldValue: any) -> ()): Connection
	return state:Observe(path, callback)
end

--[=[ Members sorted by arrival. ]=]
function SessionClient.GetMembers(): { MemberInfo }
	return sortedMembers(state:Get("Members"))
end

--[=[ Calls `callback(members)` with the sorted member list now and on every change. ]=]
function SessionClient.ObserveMembers(callback: (members: { MemberInfo }) -> ()): Connection
	return state:Observe("Members", function(members)
		callback(sortedMembers(members))
	end)
end

function SessionClient.IsLeader(): boolean
	return state:Get("Leader") == localPlayer.UserId
end

--[=[ True when this player has voted to replay. ]=]
function SessionClient.HasVoted(userId: number?): boolean
	return state:Get({ "ReplayVotes", tostring(userId or localPlayer.UserId) }) == true
end

--[=[ Seconds until a server time such as "StartBy" or "ReturnAt", or nil when unset. ]=]
function SessionClient.TimeUntil(path: Path.Path): number?
	local at = state:Get(path)
	if type(at) ~= "number" then
		return nil
	end
	return math.max(at - Workspace:GetServerTimeNow(), 0)
end

--[=[ Vote to play again (after the run ends). ]=]
function SessionClient.VoteReplay()
	task.spawn(function()
		Net.Event(COMMAND_REMOTE):FireServer("VoteReplay")
	end)
end

--[=[ Go back to the lobby (this player only). ]=]
function SessionClient.ReturnToLobby()
	task.spawn(function()
		Net.Event(COMMAND_REMOTE):FireServer("Return")
	end)
end

return SessionClient
