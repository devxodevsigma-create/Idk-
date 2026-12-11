--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local Session = require(ServerScriptService.NovaCoopServer.Session)
local Teleport = require(ServerScriptService.NovaCoopServer.Teleport)

local LOBBY = 555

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

local function newSession(config)
	Teleport.Simulate = false
	Teleport.RetryDelay = 0.2
	config = config or {}
	config.LobbyPlaceId = config.LobbyPlaceId or LOBBY
	local session = Session.new(config)
	H.onCleanup(function()
		session:Destroy()
		Teleport.Simulate = nil
	end)
	return session
end

local function partyData(members, leader, extra)
	local data = {
		NovaCoopParty = {
			Id = "party-1",
			LobbyId = "Elevator",
			ServerId = "srv",
			Leader = leader,
			Members = members,
			Capacity = #members,
		},
	}
	for key, value in extra or {} do
		data[key] = value
	end
	return { SourcePlaceId = 777, TeleportData = data }
end

local function arrive(userId, joinData)
	return join(`Player{userId}`, userId, { joinData = joinData })
end

local function command(player, ...)
	H.fireServer(player, ReplicatedStorage.NovaKitNet.NovaCoopSession, ...)
	H.wait(0.1)
end

local function notices(player)
	local list = {}
	for _, entry in H.sent do
		if entry.player == player and entry.name == "NovaCoopSessionNotice" then
			table.insert(list, entry.args[1])
		end
	end
	return list
end

describe("starting", function()
	it("begins as soon as the test party is here when there is no party data", function()
		local session = newSession()
		local began = {}
		session.Began:Connect(function(round)
			table.insert(began, round)
		end)
		session:Start()
		expect(session.State):toBe("Waiting")
		local player = join()
		expect(session.State):toBe("Running")
		expect(began):toEqual({ 1 })
		expect(session:GetMembers()):toEqual({ player })
		expect(session:GetLeader()):toBe(player)
	end)

	it("counts players already in the server when it starts", function()
		local player = join()
		local session = newSession()
		session:Start()
		expect(session:IsMember(player)):toBe(true)
		expect(session.State):toBe("Running")
	end)

	it("waits for TestPartySize players", function()
		local session = newSession({ TestPartySize = 2 })
		session:Start()
		join()
		expect(session.State):toBe("Waiting")
		join()
		expect(session.State):toBe("Running")
	end)

	it("waits for every party member the lobby sent", function()
		local session = newSession()
		session:Start()
		local data = partyData({ 11, 12, 13 }, 12)
		arrive(11, data)
		arrive(13, data)
		expect(session.State):toBe("Waiting")
		local records = session:GetMemberRecords()
		local statuses = {}
		for _, record in records do
			statuses[record.UserId] = record.Status
		end
		expect(statuses):toEqual({ [11] = "Present", [12] = "Expected", [13] = "Present" })
		expect(session:GetParty().Id):toBe("party-1")
		local leader = arrive(12, data)
		expect(session.State):toBe("Running")
		expect(session:GetLeader()):toBe(leader)
	end)

	it("begins with whoever arrived after ArrivalTimeout and accepts latecomers", function()
		local session = newSession({ ArrivalTimeout = 10 })
		session:Start()
		local data = partyData({ 21, 22 }, 21)
		local first = arrive(21, data)
		H.wait(9)
		expect(session.State):toBe("Waiting")
		H.wait(1.5)
		expect(session.State):toBe("Running")
		expect(session:GetMembers()):toEqual({ first })
		local late = arrive(22, data)
		expect(session:IsMember(late)):toBe(true)
	end)

	it("can leave beginning to you", function()
		local session = newSession({ AutoBegin = false })
		session:Start()
		join()
		H.wait(60)
		expect(session.State):toBe("Waiting")
		expect(session:Begin()):toBe(true)
		expect(session.State):toBe("Running")
		expect(session:Begin()):toBe(false)
	end)

	it("exposes the lobby's custom data", function()
		local session = newSession()
		session:Start()
		arrive(31, partyData({ 31 }, 31, { Custom = { Difficulty = "Hard" } }))
		expect(session:GetParty().Custom):toEqual({ Difficulty = "Hard" })
	end)

	it("ignores party data from other places or in the wrong shape", function()
		local session = newSession({ AcceptPartyFrom = { 1 } })
		session:Start()
		arrive(41, partyData({ 41, 42 }, 41))
		expect(session:GetParty()):toBeNil()
		expect(session.State):toBe("Running")

		leave(Players:GetPlayerByUserId(41))
		session:Destroy()
		local other = newSession()
		other:Start()
		arrive(43, { TeleportData = { NovaCoopParty = { Id = 5, Members = "everyone" } } })
		expect(other:GetParty()):toBeNil()
		arrive(44, { TeleportData = { NovaCoopParty = { Id = "x", Members = { 45, -1, 1.5, "46", 45 } } } })
		-- the first valid party data wins; garbage member ids are dropped
		expect(other:GetParty().Members):toEqual({ 45 })
	end)
end)

describe("members", function()
	it("marks leavers and welcomes them back", function()
		local session = newSession({ TestPartySize = 2 })
		local removed = {}
		session.MemberRemoved:Connect(function(player)
			table.insert(removed, player)
		end)
		session:Start()
		local a = arrive(51)
		local b = arrive(52)
		leave(a)
		expect(removed):toEqual({ a })
		expect(session:GetMembers()):toEqual({ b })
		expect(session:GetLeader()):toBe(b)
		local back = arrive(51)
		expect(session:IsMember(back)):toBe(true)
		local record = session:GetMemberRecords()[1]
		expect(record.UserId):toBe(51)
		expect(record.Status):toBe("Present")
	end)

	it("hands leadership back to the party leader when they arrive", function()
		local session = newSession({ ArrivalTimeout = 1 })
		session:Start()
		local data = partyData({ 61, 62 }, 62)
		local early = arrive(61, data)
		expect(session:GetLeader()):toBe(early)
		local leader = arrive(62, data)
		expect(session:GetLeader()):toBe(leader)
		leave(leader)
		expect(session:GetLeader()):toBe(early)
	end)

	it("observes present and future members with cleanup", function()
		local session = newSession()
		session:Start()
		local first = join()
		local log = {}
		local connection = session:ObserveMembers(function(player)
			table.insert(log, "+" .. player.Name)
			return function()
				table.insert(log, "-" .. player.Name)
			end
		end)
		local second = join()
		leave(first)
		connection:Disconnect()
		expect(log):toEqual({ "+" .. first.Name, "+" .. second.Name, "-" .. first.Name, "-" .. second.Name })
	end)
end)

describe("ending and replaying", function()
	it("completes with a result and fails with a reason", function()
		local session = newSession()
		local ended = {}
		session.Ended:Connect(function(state, result)
			table.insert(ended, { state, result })
		end)
		session:Start()
		join()
		expect(session:Complete({ Ending = "Warm" })):toBe(true)
		expect(session.State):toBe("Completed")
		expect(session:Complete()):toBe(false)
		expect(session:Fail("late")):toBe(false)
		session:Replay()
		expect(session:Fail("Frozen")):toBe(true)
		expect(ended):toEqual({ { "Completed", { Ending = "Warm" } }, { "Failed", { Reason = "Frozen" } } })
	end)

	it("replays when the leader votes", function()
		local session = newSession({ TestPartySize = 2 })
		local rounds = {}
		session.Began:Connect(function(round)
			table.insert(rounds, round)
		end)
		session:Start()
		local leader = join()
		local member = join()
		expect(session:VoteReplay(leader)):toBe(false) -- still running
		session:Complete()
		command(member, "VoteReplay")
		expect(session.State):toBe("Completed")
		command(leader, "VoteReplay")
		expect(session.State):toBe("Running")
		expect(session.Round):toBe(2)
		expect(rounds):toEqual({ 1, 2 })
		expect(session:GetResult()):toBeNil()
	end)

	it("replays when everyone has voted under the Everyone rule", function()
		local session = newSession({ TestPartySize = 3, ReplayRule = "Everyone" })
		session:Start()
		local a, b, c = join(), join(), join()
		session:Fail("oops")
		session:VoteReplay(a)
		session:VoteReplay(b)
		expect(session.State):toBe("Failed")
		leave(c) -- the last holdout leaves: everyone left has voted
		expect(session.State):toBe("Running")
	end)
end)

describe("returning to the lobby", function()
	it("sends everyone back with the run's result", function()
		local session = newSession({
			ReturnData = function(s)
				return { Rounds = s.Round }
			end,
		})
		session:Start()
		local data = partyData({ 71, 72 }, 71)
		local a, b = arrive(71, data), arrive(72, data)
		session:Complete({ Ending = "Warm" })
		local result = session:ReturnToLobby()
		expect(result.Success):toBe(true)
		local entry = H.teleport.log[1]
		expect(entry.placeId):toBe(LOBBY)
		expect(entry.players):toEqual({ a, b })
		expect(entry.data.NovaCoopReturn):toEqual({
			PartyId = "party-1",
			Round = 1,
			State = "Completed",
			Result = { Ending = "Warm" },
		})
		expect(entry.data.Custom):toEqual({ Rounds = 1 })
	end)

	it("lets one player go back on their own", function()
		local session = newSession({ TestPartySize = 2 })
		session:Start()
		local leaving, staying = join(), join()
		command(leaving, "Return")
		H.wait(0.5)
		expect(#H.teleport.log):toBe(1)
		expect(H.teleport.log[1].players):toEqual({ leaving })
		H.wait(1)
		expect(session:GetMembers()):toEqual({ staying })
	end)

	it("kicks players who can't be sent back", function()
		local session = newSession()
		session:Start()
		local player = join()
		H.teleport.asyncErrors = 10
		session:ReturnToLobby()
		H.wait(0.1)
		expect(H.kickMessage(player)):toContain("rejoin")
	end)

	it("can tell them instead of kicking", function()
		local session = newSession({ KickOnReturnFailure = false })
		session:Start()
		local player = join()
		H.teleport.initFailures[player.UserId] = { result = "GameEnded", count = 1 }
		session:ReturnToLobby()
		H.wait(1)
		expect(H.kickMessage(player)):toBeNil()
		expect(notices(player)):toEqual({ "ReturnFailed" })
	end)

	it("only simulates in Studio", function()
		local session = newSession()
		session:Start()
		Teleport.Simulate = true
		local player = join()
		local result = session:ReturnToLobby()
		expect(result.Simulated):toBe(true)
		expect(notices(player)):toEqual({ "Simulated" })
		expect(player.Parent):toBe(Players)
	end)

	it("sends everyone back automatically unless they replay", function()
		local session = newSession({ AutoReturnAfter = 20 })
		session:Start()
		local player = join()
		session:Complete()
		H.wait(10)
		session:Replay()
		H.wait(15)
		expect(#H.teleport.log):toBe(0)
		session:Complete()
		H.wait(21)
		expect(H.teleport.log[1].players):toEqual({ player })
	end)
end)

describe("SessionClient", function()
	it("mirrors the session and sends votes", function()
		local session = newSession({ TestPartySize = 2 })
		session:Start()
		local leader = join("Leader")
		local SessionClient = H.client(leader).require("ReplicatedStorage.NovaCoop.Client.SessionClient")
		local states = {}
		SessionClient.Observe("State", function(state)
			table.insert(states, state)
		end)
		H.wait(0.3)
		expect(SessionClient.Get("StartBy")):toBeTruthy()
		local friend = join("Friend")
		H.wait(0.3)
		expect(SessionClient.IsLeader()):toBe(true)
		local members = SessionClient.GetMembers()
		expect(#members):toBe(2)
		expect(members[1].Name):toBe("Leader")
		expect(members[2].Status):toBe("Present")
		session:Complete({ Ending = "Warm" })
		H.wait(0.3)
		expect(SessionClient.Get("Result")):toEqual({ Ending = "Warm" })
		SessionClient.VoteReplay()
		H.wait(0.3)
		expect(session.Round):toBe(2)
		expect(states):toEqual({ "Waiting", "Running", "Completed", "Running" })
		leave(friend)
	end)
end)
