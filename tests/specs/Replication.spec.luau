--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local DataService = require(ServerScriptService.NovaKitServer.DataService)
local StateReplicator = require(ServerScriptService.NovaKitServer.StateReplicator)
local Net = require(game:GetService("ReplicatedStorage").NovaKit.Net)

local storeCount = 0
local function newData(config)
	storeCount += 1
	config.StoreName = config.StoreName or `ReplicationSpec{storeCount}`
	local data = DataService.new(config)
	H.onCleanup(function()
		data:Destroy()
	end)
	return data
end

local function template()
	return {
		Level = 1,
		Coins = 0,
		Settings = { Music = true, Volume = 0.5 },
		Inventory = {},
		Secret = "server only",
	}
end

local REPLICATED = { "Level", "Coins", "Settings", "Inventory" }

local function joinWithClient(Data)
	local player = H.addPlayer()
	local client = H.client(player)
	local PlayerData = client.require("ReplicatedStorage.NovaKit.Client.PlayerData")
	expect(PlayerData:WaitForReady(10)):toBe(true)
	expect(Data:IsLoaded(player)):toBe(true)
	return player, PlayerData, client
end

local function setup(config)
	local Data = newData(config or { Template = template(), Replicate = REPLICATED })
	Data:Start()
	local player, PlayerData, client = joinWithClient(Data)
	return Data, player, PlayerData, client
end

-- Messages the server sent to `player` on a channel ("snapshot", "patch" or "clear").
local function messages(player, channel, kind)
	local list = {}
	for _, entry in H.sent do
		if
			entry.player == player
			and entry.name == `NovaKitState_{channel}`
			and (kind == nil or entry.args[1] == kind)
		then
			table.insert(list, entry)
		end
	end
	return list
end

describe("replicated player data", function()
	it("sends the client a snapshot of the replicated keys only", function()
		local _, _, PlayerData = setup()
		expect(PlayerData:Get("Level")):toBe(1)
		expect(PlayerData:Get("Settings.Music")):toBe(true)
		expect(PlayerData:Get("Secret")):toBeNil()
		expect(PlayerData:Get("_Version")):toBeNil()
		local keys = {}
		for key in PlayerData:Get() do
			table.insert(keys, key)
		end
		table.sort(keys)
		expect(keys):toEqual({ "Coins", "Inventory", "Level", "Settings" })
	end)

	it("gives the client frozen values", function()
		local _, _, PlayerData = setup()
		local settings = PlayerData:Get("Settings")
		expect(table.isfrozen(settings)):toBe(true)
		expect(function()
			settings.Music = false
		end):toThrow()
		expect(table.isfrozen(PlayerData:Get())):toBe(true)
	end)

	it("delivers changes after the network delay", function()
		local Data, player, PlayerData = setup()
		Data:Set(player, "Level", 5)
		expect(PlayerData:Get("Level")):toBe(1)
		H.wait(0.1)
		expect(PlayerData:Get("Level")):toBe(5)
	end)

	it("sends many changes in one frame as one message with the latest values", function()
		local Data, player, PlayerData = setup()
		H.takeSent()
		for _ = 1, 100 do
			Data:Increment(player, "Coins", 1)
		end
		Data:Set(player, "Settings.Music", false)
		Data:Set(player, "Settings", { Music = true, Volume = 1 })
		H.wait(0.2)
		local patches = messages(player, "Data", "patch")
		expect(#patches):toBe(1)
		expect(#patches[1].args[2]):toBe(2) -- Coins, Settings
		expect(PlayerData:Get("Coins")):toBe(100)
		expect(PlayerData:Get("Settings")):toEqual({ Music = true, Volume = 1 })
	end)

	it("limits sends per player to ReplicationRate", function()
		local config = { Template = template(), Replicate = REPLICATED, ReplicationRate = 4 }
		local Data, player, PlayerData = setup(config)
		H.takeSent()
		for _ = 1, 128 do -- one change every frame for two seconds
			Data:Increment(player, "Coins", 1)
			H.wait()
		end
		H.wait(0.5)
		local count = #messages(player, "Data", "patch")
		expect(count >= 6 and count <= 10):toBe(true)
		expect(PlayerData:Get("Coins")):toBe(128)
	end)

	it("never sends private keys", function()
		local Data, player = setup()
		Data:Set(player, "Secret", "still server only")
		Data:ClaimOnce(player, "Code:SECRET")
		Data:Increment(player, "Coins", 1)
		H.wait(0.2)
		for _, entry in H.sent do
			local text = H.inspect(entry.args)
			expect(text).never:toContain("server only")
			expect(text).never:toContain("Code:SECRET")
			expect(text).never:toContain("_Version")
		end
	end)

	it("sends each player only their own data", function()
		local Data, alice, AliceData = setup()
		local bob, BobData = joinWithClient(Data)
		Data:Set(alice, "Level", 111)
		Data:Set(bob, "Level", 222)
		H.wait(0.2)
		expect(AliceData:Get("Level")):toBe(111)
		expect(BobData:Get("Level")):toBe(222)
		for _, entry in H.sent do
			if entry.player == bob then
				expect(H.inspect(entry.args)).never:toContain("111")
			end
		end
	end)

	it("lets a client that starts late catch up", function()
		local Data = newData({ Template = template(), Replicate = REPLICATED })
		Data:Start()
		local player = H.addPlayer()
		Data:WaitForData(player, 10)
		Data:Set(player, "Level", 42)
		H.wait(1)
		local PlayerData = H.client(player).require("ReplicatedStorage.NovaKit.Client.PlayerData")
		expect(PlayerData:IsReady()):toBe(false)
		expect(PlayerData:WaitForReady(10)):toBe(true)
		expect(PlayerData:Get("Level")):toBe(42)
	end)

	it("replicates array changes", function()
		local Data, player, PlayerData = setup()
		Data:Insert(player, "Inventory", { Id = "Sword" })
		Data:Insert(player, "Inventory", { Id = "Bow" })
		H.wait(0.1)
		expect(PlayerData:Get("Inventory")):toEqual({ { Id = "Sword" }, { Id = "Bow" } })
		Data:Set(player, { "Inventory", 2, "Level" }, 3)
		H.wait(0.1)
		expect(PlayerData:Get({ "Inventory", 2, "Level" })):toBe(3)
		Data:Remove(player, "Inventory", 1)
		H.wait(0.1)
		expect(PlayerData:Get("Inventory")):toEqual({ { Id = "Bow", Level = 3 } })
	end)
end)

describe("client listeners", function()
	it("Observe calls back with the current value, then on every change", function()
		local Data, player, PlayerData = setup()
		local calls = {}
		PlayerData:Observe("Coins", function(value, old)
			table.insert(calls, { value, old })
		end)
		expect(calls):toEqual({ { 0 } })
		Data:Set(player, "Coins", 5)
		H.wait(0.1)
		expect(calls):toEqual({ { 0 }, { 5, 0 } })
	end)

	it("Observe waits for the snapshot when called early", function()
		local Data = newData({ Template = template(), Replicate = REPLICATED })
		Data:Start()
		local player = H.addPlayer()
		local PlayerData = H.client(player).require("ReplicatedStorage.NovaKit.Client.PlayerData")
		local calls = {}
		PlayerData:Observe("Level", function(value)
			table.insert(calls, value)
		end)
		expect(#calls):toBe(0)
		PlayerData:WaitForReady(10)
		expect(calls):toEqual({ 1 })
	end)

	it("OnChanged fires only when the value at the path changes", function()
		local Data, player, PlayerData = setup()
		local music, settings = {}, 0
		PlayerData:OnChanged("Settings.Music", function(value, old)
			table.insert(music, { value, old })
		end)
		PlayerData:OnChanged("Settings", function()
			settings += 1
		end)
		Data:Set(player, "Settings.Volume", 0.1) -- sibling changed, Music did not
		H.wait(0.1)
		expect(#music):toBe(0)
		expect(settings):toBe(1)
		Data:Set(player, "Settings", { Music = false, Volume = 0.1 }) -- parent replaced
		H.wait(0.1)
		expect(music):toEqual({ { false, true } })
		expect(settings):toBe(2)
	end)

	it("keeps listeners on { 'Inventory', 1 } and 'Inventory.1' apart", function()
		local Data, player, PlayerData = setup()
		local byIndex, byString = {}, {}
		PlayerData:OnChanged({ "Inventory", 1 }, function(value)
			table.insert(byIndex, value)
		end)
		PlayerData:OnChanged("Inventory.1", function(value)
			table.insert(byString, value)
		end)
		Data:Insert(player, "Inventory", "Sword")
		H.wait(0.1)
		expect(byIndex):toEqual({ "Sword" })
		expect(#byString):toBe(0)
	end)

	it("stops calling back after Disconnect", function()
		local Data, player, PlayerData = setup()
		local count = 0
		local connection = PlayerData:Observe("Coins", function()
			count += 1
		end)
		connection:Disconnect()
		Data:Set(player, "Coins", 9)
		H.wait(0.1)
		expect(count):toBe(1)
	end)

	it("works the same with deferred signal behavior", function()
		H.signalBehavior = "Deferred"
		local Data, player, PlayerData = setup()
		local seen = {}
		PlayerData:Observe("Level", function(value)
			table.insert(seen, value)
		end)
		Data:Set(player, "Level", 2)
		H.wait(0.2)
		expect(seen):toEqual({ 1, 2 })
	end)
end)

describe("StateReplicator", function()
	local function newReplicator(channel, options)
		local replicator = StateReplicator.new(channel, options)
		H.onCleanup(function()
			replicator:Destroy()
		end)
		return replicator
	end

	local function clientState(player, channel)
		local client = H.client(player)
		return client.require("ReplicatedStorage.NovaKit.Client.ReplicatedState").get(channel)
	end

	it("answers a client that asked before Track was called", function()
		local replicator = newReplicator("Early")
		local player = H.addPlayer()
		local state = clientState(player, "Early")
		H.wait(0.5)
		expect(state:IsReady()):toBe(false)
		replicator:Track(player, { Boost = 2 })
		H.wait(0.1)
		expect(state:Get("Boost")):toBe(2)
	end)

	it("only sends the allowed keys, and ignores changes elsewhere", function()
		local replicator = newReplicator("Allowed")
		local player = H.addPlayer()
		local data = { Public = 1, Hidden = "x" }
		replicator:Track(player, data, { "Public" })
		local state = clientState(player, "Allowed")
		state:WaitForReady(10)
		H.takeSent()
		data.Hidden = "y"
		replicator:Changed(player, "Hidden")
		data.Public = 2
		replicator:Changed(player, "Public")
		H.wait(0.1)
		expect(state:Get("Public")):toBe(2)
		expect(state:Get("Hidden")):toBeNil()
		for _, entry in H.sent do
			expect(H.inspect(entry.args)).never:toContain("Hidden")
		end
	end)

	it("clears the client on Untrack and sends a new snapshot on Track", function()
		local replicator = newReplicator("Cycle")
		local player = H.addPlayer()
		replicator:Track(player, { Round = 1 })
		local state = clientState(player, "Cycle")
		state:WaitForReady(10)
		local seen = {}
		state:OnChanged("Round", function(value)
			table.insert(seen, value or "nil")
		end)
		replicator:Untrack(player)
		H.wait(0.1)
		expect(state:IsReady()):toBe(false)
		expect(state:Get()):toBeNil()
		expect(replicator:IsTracking(player)):toBe(false)
		replicator:Track(player, { Round = 2 })
		H.wait(0.1)
		expect(state:Get("Round")):toBe(2)
		expect(seen):toEqual({ "nil", 2 })
	end)

	it("collapses very many pending paths into their top-level keys", function()
		local replicator = newReplicator("Many")
		local player = H.addPlayer()
		local data = { Grid = {}, Other = {} }
		for i = 1, 100 do
			data.Grid[`Cell{i}`] = 0
		end
		replicator:Track(player, data)
		local state = clientState(player, "Many")
		state:WaitForReady(10)
		H.takeSent()
		for i = 1, 100 do
			data.Grid[`Cell{i}`] = i
			replicator:Changed(player, { "Grid", `Cell{i}` })
		end
		H.wait(0.1)
		local patches = messages(player, "Many", "patch")
		expect(#patches):toBe(1)
		expect(#patches[1].args[2]):toBe(1) -- just "Grid"
		expect(state:Get("Grid.Cell100")):toBe(100)
		expect(state:Get("Grid.Cell1")):toBe(1)
	end)

	it("ignores invalid requests and snapshot spam from clients", function()
		local replicator = newReplicator("Spam")
		local rejected = {}
		local connection = Net.Rejected:Connect(function(_, name, reason)
			if name == "NovaKitState_Spam" then
				table.insert(rejected, reason)
			end
		end)
		H.onCleanup(function()
			connection:Disconnect()
		end)
		local player = H.addPlayer()
		replicator:Track(player, { Value = 1 })
		local remote = Net.Event("NovaKitState_Spam")
		H.fireServer(player, remote, "ready")
		H.wait(0.1)
		H.takeSent()
		H.fireServer(player, remote, { "give me everything" })
		for _ = 1, 10 do
			H.fireServer(player, remote, "ready")
		end
		H.wait(0.1)
		expect(#messages(player, "Spam", "snapshot")):toBe(0) -- cooldown, then rate limit
		expect(rejected[1]):toBe("arguments")
		expect(#rejected >= 9):toBe(true)
	end)

	it("requires unique channel names until destroyed", function()
		local first = StateReplicator.new("Unique")
		expect(function()
			StateReplicator.new("Unique")
		end):toThrow('channel "Unique" already exists')
		first:Destroy()
		local second = StateReplicator.new("Unique")
		second:Destroy()
	end)
end)
