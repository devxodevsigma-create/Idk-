--!nocheck
-- Runs examples/basic (server Script + one client LocalScript) end to end.

local ServerScriptService = game:GetService("ServerScriptService")
local ProfileStore = require(ServerScriptService.NovaKitServer.Packages.ProfileStore)
local Net = require(game:GetService("ReplicatedStorage").NovaKit.Net)

local started = false
local Data, Currency

local function startExample()
	if started then
		return
	end
	started = true
	H.server.run(H.find("ServerScriptService.Example.Main"))
	Data = require(H.find("ServerScriptService.Example.Services.Data"))
	Currency = require(H.find("ServerScriptService.Example.Services.Currency"))
end

local function printed(text)
	for _, line in H.prints do
		if line == text then
			return true
		end
	end
	return false
end

describe("examples/basic", function()
	it("redeems a code, clicks and buys an item", function()
		startExample()
		local player = H.addPlayer("Demo", 9001)
		H.client(player).run(H.find("StarterPlayer.StarterPlayerScripts.Example.Main"))
		H.wait(10)

		expect(Currency:Get(player, "Coins")):toBe(500 + 5 - 300)
		expect(Data:Get(player, "Clicks")):toBe(5)
		expect(Data:Get(player, "Inventory")):toEqual({ { Id = "Sword", Level = 1 } })
		expect(Data:Get(player, "LastLogin") > 0):toBe(true)
		expect(player.leaderstats.Coins.Value):toBe(205)

		expect(printed("[Example] Replicated keys: Clicks, Currencies, Inventory, Level, Settings")):toBe(true)
		expect(printed("[Example] Redeem LAUNCH: true (Redeemed)")):toBe(true)
		expect(printed("[Example] Coins: 205")):toBe(true)
		expect(printed("[Example] Buy Sword: true (Bought)")):toBe(true)
		expect(printed("[Example] Can afford a Shield: false")):toBe(true)
		expect(#H.warnings):toBe(0)
	end)

	it("does not let a code be redeemed twice or a client choose prices", function()
		startExample()
		local player = H.addPlayer("Cheater", 9002)
		Data:WaitForData(player, 10)
		local redeem = Net.Function("RedeemCode")
		expect(H.invokeServer(player, redeem, "gems")):toBe(true)
		local ok, message = H.invokeServer(player, redeem, "GEMS")
		expect(ok):toBe(false)
		expect(message):toBe("Already redeemed")
		expect(Currency:Get(player, "Gems")):toBe(5)

		expect(H.invokeServer(player, Net.Function("Buy"), "Nuke")):toBeNil() -- not an item
		expect(H.invokeServer(player, Net.Function("Buy"), "Sword")):toBe(false) -- can't afford
		for _ = 1, 30 do
			H.fireServer(player, Net.Event("Click"))
		end
		H.fireServer(player, Net.Event("Click"), 1000) -- extra argument: dropped
		H.wait(0.5)
		expect(Currency:Get(player, "Coins")):toBe(10) -- rate limited to the burst of 10
	end)

	it("migrates data saved by the early build", function()
		local store = ProfileStore.New("NovaKitExample_PlayerData", {})
		local profile = store:StartSessionAsync("Player_9003")
		profile.Data = { Clicks = 12, Settings = { Music = "off" } }
		profile:EndSession()
		H.wait(0.5)

		startExample()
		local player = H.addPlayer("Veteran", 9003)
		local data = Data:WaitForData(player, 10)
		expect(data._Version):toBe(1)
		expect(data.Settings.Music):toBe(false)
		expect(data.Clicks):toBe(12)
		expect(Currency:Get(player, "Coins")):toBe(0)
	end)
end)
