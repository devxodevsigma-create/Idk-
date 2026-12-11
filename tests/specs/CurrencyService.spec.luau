--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local DataService = require(ServerScriptService.NovaKitServer.DataService)
local CurrencyService = require(ServerScriptService.NovaKitServer.CurrencyService)
local ProfileStore = require(ServerScriptService.NovaKitServer.Packages.ProfileStore)

local storeCount = 0
local function newStoreName()
	storeCount += 1
	return `CurrencySpec{storeCount}`
end

local function newData(config)
	config.StoreName = config.StoreName or newStoreName()
	local data = DataService.new(config)
	H.onCleanup(function()
		data:Destroy()
	end)
	return data
end

local function newCurrency(Data, definitions, options)
	local currency = CurrencyService.new(Data, definitions, options)
	H.onCleanup(function()
		currency:Destroy()
	end)
	return currency
end

local DEFINITIONS = {
	Coins = { Leaderstat = true },
	Gems = { Integer = true, Default = 5, Max = 1000 },
}

local function setup(definitions, options)
	local Data = newData({ Template = {} })
	local Currency = newCurrency(Data, definitions or DEFINITIONS, options)
	Data:Start()
	local player = H.addPlayer()
	assert(Data:WaitForData(player, 10), "data did not load")
	return Currency, player, Data
end

local function recordChanges(Currency)
	local changes = {}
	Currency.Changed:Connect(function(player, name, balance, delta, reason)
		table.insert(changes, { player = player, name = name, balance = balance, delta = delta, reason = reason })
	end)
	return changes
end

describe("CurrencyService balances", function()
	it("starts players at each currency's default", function()
		local Currency, player, Data = setup()
		expect(Currency:Get(player, "Coins")):toBe(0)
		expect(Currency:Get(player, "Gems")):toBe(5)
		expect(Data:Get(player, "Currencies")):toEqual({ Coins = 0, Gems = 5 })
	end)

	it("Add returns the new balance and reports the change", function()
		local Currency, player = setup()
		local changes = recordChanges(Currency)
		expect(Currency:Add(player, "Coins", 25, "Click")):toBe(25)
		expect(Currency:Add(player, "Coins", 0.5)):toBe(25.5)
		expect(changes[1]):toEqual({ player = player, name = "Coins", balance = 25, delta = 25, reason = "Click" })
		expect(changes[2].reason):toBeNil()
	end)

	it("Spend only succeeds when the player can afford it", function()
		local Currency, player = setup()
		local changes = recordChanges(Currency)
		Currency:Add(player, "Coins", 10)
		expect(Currency:Spend(player, "Coins", 15)):toBe(false)
		expect(Currency:Get(player, "Coins")):toBe(10)
		expect(Currency:Spend(player, "Coins", 10, "Shop")):toBe(true)
		expect(Currency:Get(player, "Coins")):toBe(0)
		expect(Currency:Spend(player, "Coins", 0)):toBe(true) -- free, and nothing changes
		expect(#changes):toBe(2)
		expect(changes[2].delta):toBe(-10)
	end)

	it("SpendMany pays every cost or none", function()
		local Currency, player = setup()
		Currency:Add(player, "Coins", 100)
		expect(Currency:SpendMany(player, { Coins = 50, Gems = 6 })):toBe(false)
		expect(Currency:Get(player, "Coins")):toBe(100)
		expect(Currency:Get(player, "Gems")):toBe(5)
		expect(Currency:SpendMany(player, { Coins = 50, Gems = 5 }, "Pet")):toBe(true)
		expect(Currency:Get(player, "Coins")):toBe(50)
		expect(Currency:Get(player, "Gems")):toBe(0)
	end)

	it("AddMany checks every amount before changing anything", function()
		local Currency, player = setup()
		expect(function()
			Currency:AddMany(player, { Coins = 5, Nope = 1 })
		end):toThrow('unknown currency "Nope"')
		expect(function()
			Currency:AddMany(player, { Coins = 5, Gems = -1 })
		end):toThrow("must be a finite number >= 0")
		expect(Currency:Get(player, "Coins")):toBe(0)
		expect(Currency:AddMany(player, { Coins = 5, Gems = 2 })):toBe(true)
		expect(Currency:Get(player, "Coins")):toBe(5)
		expect(Currency:Get(player, "Gems")):toBe(7)
	end)

	it("rejects invalid amounts and unknown currencies", function()
		local Currency, player = setup()
		local bad = {
			function()
				Currency:Add(player, "Coins", -1)
			end,
			function()
				Currency:Add(player, "Coins", 0 / 0)
			end,
			function()
				Currency:Add(player, "Coins", math.huge)
			end,
			function()
				Currency:Add(player, "Coins", "5")
			end,
			function()
				Currency:Spend(player, "Coins", -5)
			end,
			function()
				Currency:CanAfford(player, "Coins", 0 / 0)
			end,
			function()
				Currency:Set(player, "Coins", -1)
			end,
		}
		for _, call in bad do
			expect(call):toThrow("must be a finite number >= 0")
		end
		expect(function()
			Currency:Add(player, "Gems", 1.5)
		end):toThrow("only accepts whole amounts")
		expect(function()
			Currency:Add(player, "Diamonds", 1)
		end):toThrow('unknown currency "Diamonds"')
		expect(Currency:Get(player, "Coins")):toBe(0)
	end)

	it("caps balances at Max", function()
		local Currency, player = setup()
		local changes = recordChanges(Currency)
		expect(Currency:Add(player, "Gems", 2000)):toBe(1000)
		expect(Currency:Add(player, "Gems", 1)):toBe(1000)
		expect(#changes):toBe(1)
		expect(changes[1].delta):toBe(995)
		expect(function()
			Currency:Set(player, "Gems", 1001)
		end):toThrow("above Max")
	end)

	it("handles very large balances without reaching infinity", function()
		local Currency, player = setup()
		expect(Currency:Add(player, "Coins", 1e300)):toBe(1e300)
		expect(Currency:Add(player, "Coins", 1e300)):toBe(2e300)
		Currency:Set(player, "Coins", 1e308)
		expect(Currency:Add(player, "Coins", 1e308)):toBe(1e308) -- capped at the default Max
		expect(Currency:Spend(player, "Coins", 1e307)):toBe(true)
		expect(Currency:Get(player, "Coins")):toBe(1e308 - 1e307)
	end)

	it("Set changes the balance directly", function()
		local Currency, player = setup()
		local changes = recordChanges(Currency)
		expect(Currency:Set(player, "Coins", 42, "Admin")):toBe(true)
		expect(Currency:Get(player, "Coins")):toBe(42)
		expect(changes[1].delta):toBe(42)
		expect(changes[1].reason):toBe("Admin")
	end)

	it("CanAfford and CanAffordAll", function()
		local Currency, player = setup()
		Currency:Add(player, "Coins", 100)
		expect(Currency:CanAfford(player, "Coins", 100)):toBe(true)
		expect(Currency:CanAfford(player, "Coins", 101)):toBe(false)
		expect(Currency:CanAffordAll(player, { Coins = 100, Gems = 5 })):toBe(true)
		expect(Currency:CanAffordAll(player, { Coins = 100, Gems = 6 })):toBe(false)
	end)

	it("does nothing while the player's data isn't loaded", function()
		local Data = newData({ Template = {} })
		local Currency = newCurrency(Data, DEFINITIONS)
		local player = H.addPlayer() -- Data never started
		expect(Currency:Get(player, "Coins")):toBeNil()
		expect(Currency:Add(player, "Coins", 1)):toBeNil()
		expect(Currency:AddMany(player, { Coins = 1 })):toBe(false)
		expect(Currency:Spend(player, "Coins", 0)):toBe(false)
		expect(Currency:SpendMany(player, { Coins = 0 })):toBe(false)
		expect(Currency:Set(player, "Coins", 1)):toBe(false)
		expect(Currency:CanAfford(player, "Coins", 0)):toBe(false)
	end)
end)

describe("CurrencyService safety", function()
	it("never spends the same coins twice when purchases run at the same time", function()
		local Currency, player = setup()
		Currency:Add(player, "Coins", 100)
		local bought = 0
		for _ = 1, 10 do
			task.spawn(function()
				task.wait(math.random() * 0.1) -- requests arrive in the same few frames
				if Currency:Spend(player, "Coins", 30, "Race") then
					bought += 1
				end
			end)
		end
		H.wait(0.5)
		expect(bought):toBe(3)
		expect(Currency:Get(player, "Coins")):toBe(10)
	end)

	it("AddMany and SpendMany keep changes that listeners make while they run", function()
		-- A listener that reacts to the first currency in a batch by changing another one must
		-- not have its change overwritten by the rest of the batch. Which currency is written
		-- first isn't specified, so the listener boosts "the other one" and the test checks totals.
		local Currency, player, Data = setup({ Coins = {}, Gems = {} })
		Currency:AddMany(player, { Coins = 500, Gems = 5 })
		local other = { Coins = "Gems", Gems = "Coins" }
		local boosted = false
		Currency.Changed:Connect(function(changedPlayer, name, _, _, reason)
			if reason == "Batch" and not boosted then
				boosted = true
				Currency:Add(changedPlayer, other[name], 10, "Bonus")
			end
		end)
		local function total()
			return Currency:Get(player, "Coins") + Currency:Get(player, "Gems")
		end

		expect(Currency:SpendMany(player, { Coins = 100, Gems = 1 }, "Batch")):toBe(true)
		expect(boosted):toBe(true)
		expect(total()):toBe(505 - 101 + 10)

		boosted = false
		expect(Currency:AddMany(player, { Coins = 100, Gems = 1 }, "Batch")):toBe(true)
		expect(boosted):toBe(true)
		expect(total()):toBe(414 + 101 + 10)

		-- The same through a DataService listener on the balances.
		local reacted = false
		Data:OnChanged("Currencies", function(changedPlayer)
			if not reacted then
				reacted = true
				Currency:Add(changedPlayer, "Coins", 7, "Listener")
			end
		end)
		expect(Currency:SpendMany(player, { Coins = 1, Gems = 1 })):toBe(true)
		expect(reacted):toBe(true)
		expect(total()):toBe(525 - 2 + 7)
	end)

	it("keeps up with very frequent transactions", function()
		local Currency, player = setup()
		local started = H.cpuClock()
		for _ = 1, 20000 do
			Currency:Add(player, "Coins", 1)
		end
		for _ = 1, 5000 do
			Currency:Spend(player, "Coins", 2)
		end
		expect(Currency:Get(player, "Coins")):toBe(10000)
		H.log(
			`        (25,000 transactions took {math.floor((H.cpuClock() - started) * 1000)} ms of CPU in the Luau CLI)`
		)
		H.takeSent()
		H.wait(0.5)
		local patches = 0
		for _, entry in H.sent do
			if entry.player == player and entry.args[1] == "patch" then
				patches += 1
			end
		end
		expect(patches <= 1):toBe(true) -- all of it was one frame, so at most one message
	end)

	it("repairs invalid saved balances when the player joins", function()
		local storeName = newStoreName()
		local store = ProfileStore.New(storeName, {})
		local profile = store:StartSessionAsync("Player_8001")
		profile.Data = { Currencies = { Coins = -5, Gems = 2.5, Stars = 500, Tokens = "lots" } }
		profile:EndSession()
		H.wait(0.5)

		local Data = newData({ StoreName = storeName, Template = {} })
		local Currency = newCurrency(Data, {
			Coins = {},
			Gems = { Integer = true },
			Stars = { Max = 100 },
			Tokens = { Default = 7 },
		})
		Data:Start()
		local player = H.addPlayer("Corrupt", 8001)
		Data:WaitForData(player, 10)
		expect(Currency:Get(player, "Coins")):toBe(0)
		expect(Currency:Get(player, "Gems")):toBe(2)
		expect(Currency:Get(player, "Stars")):toBe(100)
		expect(Currency:Get(player, "Tokens")):toBe(7)
		expect(H.warned("saved Coins was -5; corrected to 0")):toBe(true)
	end)

	it("resets a balances table that was overwritten with something else", function()
		local storeName = newStoreName()
		local store = ProfileStore.New(storeName, {})
		local profile = store:StartSessionAsync("Player_8002")
		profile.Data = { Currencies = 12 }
		profile:EndSession()
		H.wait(0.5)

		local Data = newData({ StoreName = storeName, Template = {} })
		local Currency = newCurrency(Data, DEFINITIONS)
		Data:Start()
		local player = H.addPlayer("Overwritten", 8002)
		Data:WaitForData(player, 10)
		expect(Currency:Get(player, "Gems")):toBe(5)
		expect(Currency:Add(player, "Coins", 3)):toBe(3)
		expect(H.warned("was not a table of balances")):toBe(true)
	end)

	it("rejects invalid definitions", function()
		local Data = newData({ Template = {} })
		expect(function()
			CurrencyService.new(Data, { Coins = { Default = 10, Max = 5 } })
		end):toThrow("Default must be between 0 and Max")
		expect(function()
			CurrencyService.new(Data, { Coins = { Max = -1 } })
		end):toThrow("Max must be a finite number >= 0")
		expect(function()
			CurrencyService.new(Data, { Gems = { Integer = true, Default = 0.5 } })
		end):toThrow("Default must be whole")
	end)
end)

describe("CurrencyService leaderstats", function()
	it("shows leaderstat currencies and refreshes them at most every interval", function()
		local Currency, player = setup(DEFINITIONS, { LeaderstatInterval = 0.5 })
		local leaderstats = player:FindFirstChild("leaderstats")
		expect(leaderstats).never:toBeNil()
		local coins = leaderstats:FindFirstChild("Coins")
		expect(coins.ClassName):toBe("NumberValue")
		expect(leaderstats:FindFirstChild("Gems")):toBeNil()
		local updates = 0
		coins.Changed:Connect(function()
			updates += 1
		end)
		H.wait(1)
		for _ = 1, 50 do
			Currency:Add(player, "Coins", 1)
			H.wait()
		end
		H.wait(1)
		expect(coins.Value):toBe(50)
		expect(updates <= 3):toBe(true) -- about 0.8s of changes, refreshed every 0.5s

		Currency:AddMany(player, { Coins = 25, Gems = 1 })
		H.wait(1)
		expect(coins.Value):toBe(75)
		Currency:SpendMany(player, { Coins = 70, Gems = 1 })
		H.wait(1)
		expect(coins.Value):toBe(5)
	end)

	it("adds to an existing leaderstats folder and leaves it in place", function()
		local Data = newData({ Template = {} })
		local Currency = newCurrency(Data, DEFINITIONS)
		local Players = game:GetService("Players")
		local connection = Players.PlayerAdded:Connect(function(player)
			local folder = Instance.new("Folder")
			folder.Name = "leaderstats"
			local kills = Instance.new("IntValue")
			kills.Name = "Kills"
			kills.Parent = folder
			folder.Parent = player
		end)
		H.onCleanup(function()
			connection:Disconnect()
		end)
		Data:Start()
		local player = H.addPlayer()
		Data:WaitForData(player, 10)
		local folder = player.leaderstats
		expect(folder:FindFirstChild("Kills")).never:toBeNil()
		expect(folder:FindFirstChild("Coins")).never:toBeNil()
		Currency:Destroy()
		expect(folder.Parent):toBe(player)
		expect(folder:FindFirstChild("Coins")):toBeNil()
		expect(folder:FindFirstChild("Kills")).never:toBeNil()
	end)

	it("removes the folder it created when it is destroyed", function()
		local Currency, player = setup()
		local folder = player.leaderstats
		Currency:Destroy()
		expect(folder.Parent):toBeNil()
		expect(player:FindFirstChild("leaderstats")):toBeNil()
	end)
end)

describe("CurrencyClient", function()
	it("reads replicated balances on the client", function()
		local Currency, player = setup()
		local client = H.client(player)
		local CurrencyClient = client.require("ReplicatedStorage.NovaKit.Client.CurrencyClient")
		local seen = {}
		CurrencyClient.Observe("Coins", function(balance, old)
			table.insert(seen, { balance, old })
		end)
		client.require("ReplicatedStorage.NovaKit.Client.PlayerData"):WaitForReady(10)
		expect(CurrencyClient.Get("Gems")):toBe(5)
		Currency:Add(player, "Coins", 30)
		H.wait(0.1)
		expect(seen):toEqual({ { 0 }, { 30, 0 } })
		expect(CurrencyClient.CanAfford("Coins", 30)):toBe(true)
		expect(CurrencyClient.CanAfford("Coins", 31)):toBe(false)
		expect(CurrencyClient.CanAffordAll({ Coins = 30, Gems = 5 })):toBe(true)
		expect(CurrencyClient.Get("Nope")):toBeNil()
	end)
end)
