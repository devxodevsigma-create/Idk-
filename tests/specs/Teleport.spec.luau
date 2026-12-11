--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local Players = game:GetService("Players")
local Teleport = require(ServerScriptService.NovaCoopServer.Teleport)

local PLACE = 4242

local function setup()
	Teleport.Simulate = false
	Teleport.RetryDelay = 0.5
	Teleport.FloodDelay = 2
	Teleport.Timeout = 30
	H.onCleanup(function()
		Teleport.Simulate = nil
	end)
	local failures = {}
	local connection = Teleport.Failed:Connect(function(player, reason, message)
		table.insert(failures, { player = player, reason = reason, message = message })
	end)
	H.onCleanup(function()
		connection:Disconnect()
	end)
	return failures
end

describe("Teleport.ToReservedServer", function()
	it("teleports the group into one new reserved server with the data", function()
		setup()
		local a, b = H.addPlayer(), H.addPlayer()
		local result = Teleport.ToReservedServer(PLACE, { a, b }, { Data = { Party = { Id = "p1" } } })
		expect(result.Success):toBe(true)
		expect(result.Simulated):toBe(false)
		expect(type(result.ServerId)):toBe("string")
		local entry = H.teleport.log[1]
		expect(entry.placeId):toBe(PLACE)
		expect(entry.serverId):toBe(result.ServerId)
		expect(entry.data):toEqual({ Party = { Id = "p1" } })
		expect(#entry.players):toBe(2)
		expect(Teleport.IsTeleporting(a)):toBe(true)
		H.wait(1)
		expect(a.Parent):toBeNil()
		expect(Teleport.IsTeleporting(a)):toBe(false)
	end)

	it("gives each call a different server unless ServerId is passed", function()
		setup()
		local first = Teleport.ToReservedServer(PLACE, { H.addPlayer() })
		local second = Teleport.ToReservedServer(PLACE, { H.addPlayer() })
		local again = Teleport.ToReservedServer(PLACE, { H.addPlayer() }, { ServerId = first.ServerId })
		expect(first.ServerId ~= second.ServerId):toBe(true)
		expect(again.ServerId):toBe(first.ServerId)
	end)

	it("retries a failing TeleportAsync call into the same server", function()
		setup()
		local player = H.addPlayer()
		H.teleport.asyncErrors = 2
		local result = Teleport.ToReservedServer(PLACE, { player })
		expect(result.Success):toBe(true)
		expect(#H.teleport.log):toBe(1)
		expect(H.teleport.log[1].serverId):toBe(result.ServerId)
	end)

	it("gives up after the attempts and releases the players", function()
		setup()
		local player = H.addPlayer()
		H.teleport.asyncErrors = 10
		local result = Teleport.ToReservedServer(PLACE, { player }, { Attempts = 2 })
		expect(result.Success):toBe(false)
		expect(result.Error):toContain("503")
		expect(Teleport.IsTeleporting(player)):toBe(false)
	end)

	it("skips players who are already teleporting", function()
		setup()
		local a, b = H.addPlayer(), H.addPlayer()
		Teleport.ToReservedServer(PLACE, { a })
		local result = Teleport.ToReservedServer(PLACE, { a, b })
		expect(result.Players):toEqual({ b })
	end)

	it("only simulates when Simulate is on", function()
		setup()
		Teleport.Simulate = true
		local player = H.addPlayer()
		local result = Teleport.ToReservedServer(PLACE, { player })
		expect(result.Success):toBe(true)
		expect(result.Simulated):toBe(true)
		expect(#H.teleport.log):toBe(0)
		expect(Teleport.IsTeleporting(player)):toBe(false)
		H.wait(1)
		expect(player.Parent):toBe(Players)
	end)

	it("simulates in Studio by default", function()
		setup()
		Teleport.Simulate = nil
		H.isStudio = true
		expect(Teleport.ToPlace(PLACE, { H.addPlayer() }).Simulated):toBe(true)
		H.isStudio = false
		expect(Teleport.ToPlace(PLACE, { H.addPlayer() }).Simulated):toBe(false)
	end)
end)

describe("failures after a teleport started", function()
	it("retries a player whose teleport failed into the same server", function()
		local failures = setup()
		local a, b = H.addPlayer(), H.addPlayer()
		H.teleport.initFailures[b.UserId] = { result = "Failure", count = 1 }
		local result = Teleport.ToReservedServer(PLACE, { a, b })
		H.wait(3)
		expect(#H.teleport.log):toBe(2)
		expect(H.teleport.log[2].players):toEqual({ b })
		expect(H.teleport.log[2].serverId):toBe(result.ServerId)
		expect(b.Parent):toBeNil()
		expect(#failures):toBe(0)
	end)

	it("waits FloodDelay before retrying a flooded teleport", function()
		setup()
		local player = H.addPlayer()
		H.teleport.initFailures[player.UserId] = { result = "Flooded", count = 1 }
		Teleport.ToReservedServer(PLACE, { player })
		H.wait(1.5)
		expect(#H.teleport.log):toBe(1)
		H.wait(1.5)
		expect(#H.teleport.log):toBe(2)
	end)

	it("reports results that can't be retried at once", function()
		local failures = setup()
		local player = H.addPlayer()
		H.teleport.initFailures[player.UserId] = { result = "GameFull", message = "full", count = 1 }
		Teleport.ToReservedServer(PLACE, { player })
		H.wait(1)
		expect(#failures):toBe(1)
		expect(failures[1].player):toBe(player)
		expect(failures[1].reason):toBe("GameFull")
		expect(Teleport.IsTeleporting(player)):toBe(false)
		expect(#H.teleport.log):toBe(1)
	end)

	it("reports a player after the retries run out", function()
		local failures = setup()
		local player = H.addPlayer()
		H.teleport.initFailures[player.UserId] = { result = "Failure", count = 10 }
		Teleport.ToReservedServer(PLACE, { player })
		H.wait(10)
		expect(#H.teleport.log):toBe(1 + Teleport.PlayerRetries)
		expect(#failures):toBe(1)
		expect(failures[1].reason):toBe("Failure")
	end)

	it("reports a player who never leaves after Timeout", function()
		local failures = setup()
		Teleport.Timeout = 5
		H.teleport.leaveDelay = 100
		local player = H.addPlayer()
		Teleport.ToReservedServer(PLACE, { player })
		H.wait(4)
		expect(#failures):toBe(0)
		H.wait(2)
		expect(#failures):toBe(1)
		expect(failures[1].reason):toBe("Timeout")
		expect(Teleport.IsTeleporting(player)):toBe(false)
	end)
end)

describe("join data", function()
	it("returns teleport data, optionally only from known places", function()
		local player = H.addPlayer("Arrival", nil, { joinData = { SourcePlaceId = 10, TeleportData = { X = 1 } } })
		expect(Teleport.GetTeleportData(player).X):toBe(1)
		expect(Teleport.GetTeleportData(player, { 10, 11 }).X):toBe(1)
		expect(Teleport.GetTeleportData(player, { 99 })):toBeNil()
		expect(Teleport.GetTeleportData(H.addPlayer())):toBeNil()
	end)

	it("detects reserved servers", function()
		expect(Teleport.IsReservedServer()):toBe(false)
		H.setGameProperty("PrivateServerId", "abc")
		expect(Teleport.IsReservedServer()):toBe(true)
		H.setGameProperty("PrivateServerOwnerId", 5)
		expect(Teleport.IsReservedServer()):toBe(false)
	end)
end)
