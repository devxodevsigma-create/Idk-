--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local DataService = require(ServerScriptService.NovaKitServer.DataService)
local ProfileStore = require(ServerScriptService.NovaKitServer.Packages.ProfileStore)

local DEFAULT_KICK = "Your data could not be loaded. Please rejoin."
local SESSION_ENDED_KICK = "Your data was opened on another server. Please rejoin."
local OUTDATED_KICK = "This server is running an older version of the game. Please rejoin."

local storeCount = 0
local function newStoreName()
	storeCount += 1
	return `DataSpec{storeCount}`
end

local function newData(config)
	config.StoreName = config.StoreName or newStoreName()
	local data = DataService.new(config)
	H.onCleanup(function()
		data:Destroy()
	end)
	return data
end

local function template()
	return { Level = 1, Coins = 0, Settings = { Music = true, Volume = 0.5 }, Inventory = {} }
end

-- A loaded player on a started service.
local function loaded(config)
	local Data = newData(config or { Template = template() })
	Data:Start()
	local player = H.addPlayer()
	local data = Data:WaitForData(player, 10)
	assert(data, "data did not load")
	return Data, player, data
end

-- Writes raw data into the offline store, as an older game version would have saved it.
local function seed(storeName, userId, data)
	local store = ProfileStore.New(storeName, {})
	local profile = store:StartSessionAsync(`Player_{userId}`)
	assert(profile, "seed: no session")
	profile.Data = data
	profile:EndSession()
	H.wait(0.5)
end

local function deepCopy(value)
	if type(value) ~= "table" then
		return value
	end
	local copy = {}
	for key, child in value do
		copy[key] = deepCopy(child)
	end
	return copy
end

describe("DataService loading", function()
	it("gives new players a copy of the template", function()
		local Data, player, data = loaded()
		expect(data.Level):toBe(1)
		expect(data.Settings.Music):toBe(true)
		expect(data._Version):toBe(0)
		expect(Data:IsLoaded(player)):toBe(true)
		expect(Data:GetData(player)):toBe(data)
		local again = template()
		expect(data.Settings == again.Settings):toBe(false)
	end)

	it("loads players who joined before Start", function()
		local Data = newData({ Template = template() })
		local player = H.addPlayer()
		H.wait(0.5)
		expect(Data:IsLoaded(player)):toBe(false)
		Data:Start()
		expect(Data:WaitForData(player, 10)).never:toBeNil()
	end)

	it("saves when the player leaves and loads the same data when they rejoin", function()
		local Data = newData({ Template = template() })
		Data:Start()
		local player = H.addPlayer("Rejoiner", 2001)
		Data:WaitForData(player, 10)
		Data:Set(player, "Level", 5)
		Data:Insert(player, "Inventory", { Id = "Sword" })
		H.removePlayer(player)
		H.wait() -- with Deferred signals, PlayerRemoving handlers run at the next resumption point
		expect(Data:IsLoaded(player)):toBe(false)
		H.wait(1)
		expect(H.kickMessage(player)):toBeNil() -- leaving ends the session; that's not a kick
		local again = H.addPlayer("Rejoiner", 2001)
		local data = Data:WaitForData(again, 10)
		expect(data.Level):toBe(5)
		expect(data.Inventory):toEqual({ { Id = "Sword" } })
	end)

	it("handles a player leaving while their data is loading", function()
		local Data = newData({ Template = template() })
		Data:Start()
		local player = H.addPlayer("Quick", 2002)
		H.removePlayer(player)
		H.wait(1)
		expect(Data:IsLoaded(player)):toBe(false)
		expect(H.kickMessage(player)):toBeNil()
		-- The session was released, so rejoining loads normally.
		local again = H.addPlayer("Quick", 2002)
		expect(Data:WaitForData(again, 10)).never:toBeNil()
	end)

	it("fills in keys that were added to the template later", function()
		local storeName = newStoreName()
		seed(storeName, 2003, { Level = 7, Settings = { Music = false } })
		local Data = newData({
			StoreName = storeName,
			Template = { Level = 1, Gems = 10, Settings = { Music = true, Volume = 0.5 } },
		})
		Data:Start()
		local data = Data:WaitForData(H.addPlayer("Old", 2003), 10)
		expect(data.Level):toBe(7)
		expect(data.Gems):toBe(10)
		expect(data.Settings):toEqual({ Music = false, Volume = 0.5 })
	end)

	it("warns once when a saved value has a different type than the template", function()
		local storeName = newStoreName()
		seed(storeName, 2004, { Rank = "gold" })
		local Data = newData({ StoreName = storeName, Template = { Rank = 1 } })
		Data:Start()
		local data = Data:WaitForData(H.addPlayer("Typed", 2004), 10)
		expect(data.Rank):toBe("gold") -- kept; fixing it is a migration's job
		expect(H.warned('saved "Rank" is a string but the template has a number')):toBe(true)
	end)

	it("can use ProfileStore's mock store", function()
		local Data = newData({ Template = template(), Mock = true })
		Data:Start()
		local player = H.addPlayer("Mocked", 2005)
		Data:WaitForData(player, 10)
		Data:Set(player, "Level", 9)
		H.removePlayer(player)
		H.wait(1)
		local data = Data:WaitForData(H.addPlayer("Mocked", 2005), 10)
		expect(data.Level):toBe(9)
	end)
end)

describe("DataService migrations", function()
	it("upgrades old data step by step, once", function()
		local storeName = newStoreName()
		seed(storeName, 3001, { Coins = 50, Level = 3 }) -- saved before versioning: no _Version
		local calls = 0
		local Data = newData({
			StoreName = storeName,
			Template = { Gold = 0, Level = 1 },
			Migrations = {
				function(data) -- 0 -> 1: Coins were renamed to Gold
					calls += 1
					data.Gold = data.Coins
					data.Coins = nil
				end,
				function(data) -- 1 -> 2: levels were rescaled; may return a new table
					calls += 1
					local upgraded = table.clone(data)
					upgraded.Level = data.Level * 10
					return upgraded
				end,
			},
		})
		Data:Start()
		local player = H.addPlayer("Old", 3001)
		local data = Data:WaitForData(player, 10)
		expect(data._Version):toBe(2)
		expect(data.Gold):toBe(50)
		expect(data.Coins):toBeNil()
		expect(data.Level):toBe(30)
		expect(calls):toBe(2)

		H.removePlayer(player)
		H.wait(1)
		data = Data:WaitForData(H.addPlayer("Old", 3001), 10)
		expect(data.Level):toBe(30)
		expect(calls):toBe(2)
	end)

	it("new players start at the current version and skip migrations", function()
		local called = false
		local _, _, data = loaded({
			Template = { Level = 1 },
			Migrations = {
				function()
					called = true
				end,
			},
		})
		expect(data._Version):toBe(1)
		expect(called):toBe(false)
	end)

	it("kicks the player and keeps the saved data when a migration fails", function()
		local storeName = newStoreName()
		seed(storeName, 3002, { Level = 3 })
		local Broken = DataService.new({
			StoreName = storeName,
			Template = { Level = 1 },
			Migrations = {
				function(data)
					data.Level = 999 -- changes the data, then fails
					error("bad migration")
				end,
			},
		})
		H.onCleanup(function()
			Broken:Destroy()
		end)
		Broken:Start()
		local player = H.addPlayer("Unlucky", 3002)
		expect(Broken:WaitForData(player, 10)):toBeNil()
		expect(H.kickMessage(player)):toBe(DEFAULT_KICK)
		expect(H.warned("migration 1 failed")):toBe(true)
		Broken:Destroy()
		H.wait(1)

		local Fixed = newData({ StoreName = storeName, Template = { Level = 1 } })
		Fixed:Start()
		local data = Fixed:WaitForData(H.addPlayer("Unlucky", 3002), 10)
		expect(data.Level):toBe(3)
	end)

	it("kicks the player when a migration produces data that can't be saved", function()
		local storeName = newStoreName()
		seed(storeName, 3003, { Level = 3 })
		local Data = newData({
			StoreName = storeName,
			Template = { Level = 1 },
			Migrations = {
				function(data)
					data.Level = 0 / 0
				end,
			},
		})
		Data:Start()
		local player = H.addPlayer("Nan", 3003)
		expect(Data:WaitForData(player, 10)):toBeNil()
		expect(H.kickMessage(player)):toBe(DEFAULT_KICK)
		expect(H.warned("can't be saved")):toBe(true)
	end)

	it("releases the session if the player leaves while a migration yields", function()
		local storeName = newStoreName()
		seed(storeName, 3005, { Level = 3 })
		local Slow = DataService.new({
			StoreName = storeName,
			Template = { Level = 1 },
			Migrations = {
				function(data)
					task.wait(2) -- migrations shouldn't yield; this one does
					data.Level += 1
				end,
			},
		})
		H.onCleanup(function()
			Slow:Destroy()
		end)
		Slow:Start()
		local player = H.addPlayer("Leaver", 3005)
		task.delay(1, H.removePlayer, player)
		H.wait(3)
		expect(Slow:IsLoaded(player)):toBe(false)
		expect(H.kickMessage(player)):toBeNil()
		Slow:Destroy()
		H.wait(1)
		-- The session was released and the migrated data was not saved.
		local Data = newData({ StoreName = storeName, Template = { Level = 1 } })
		Data:Start()
		local data = Data:WaitForData(H.addPlayer("Leaver", 3005), 10)
		expect(data.Level):toBe(3)
	end)

	it("kicks players whose data was saved by a newer version", function()
		local storeName = newStoreName()
		seed(storeName, 3004, { Level = 3, _Version = 2 })
		local Data = newData({
			StoreName = storeName,
			Template = { Level = 1 },
			Migrations = {
				function() end,
			},
		})
		Data:Start()
		local player = H.addPlayer("Future", 3004)
		expect(Data:WaitForData(player, 10)):toBeNil()
		expect(H.kickMessage(player)):toBe(OUTDATED_KICK)
	end)
end)

describe("DataService writes", function()
	it("reads and writes nested values", function()
		local Data, player, data = loaded()
		expect(Data:Get(player, "Settings.Music")):toBe(true)
		expect(Data:Set(player, "Settings.Music", false)):toBe(true)
		expect(data.Settings.Music):toBe(false)
		expect(Data:Increment(player, "Coins", 5)):toBe(5)
		expect(Data:Increment(player, "Coins", -2)):toBe(3)
		expect(Data:Update(player, "Level", function(level)
			return level * 10
		end)):toBe(true)
		expect(data.Level):toBe(10)
		expect(Data:Update(player, "Settings", function(settings)
			settings.Volume = 1
			return settings
		end)):toBe(true)
		expect(data.Settings.Volume):toBe(1)
		expect(Data:Set(player, "Settings.Volume", nil)):toBe(true)
		expect(data.Settings.Volume):toBeNil()
	end)

	it("inserts into and removes from arrays", function()
		local Data, player, data = loaded()
		expect(Data:Insert(player, "Inventory", { Id = "Sword" })):toBe(true)
		expect(Data:Insert(player, "Inventory", { Id = "Shield" }, 1)):toBe(true)
		expect(Data:Insert(player, "Inventory", { Id = "Bow" })):toBe(true)
		expect(data.Inventory):toEqual({ { Id = "Shield" }, { Id = "Sword" }, { Id = "Bow" } })
		expect(Data:Set(player, { "Inventory", 2, "Level" }, 3)):toBe(true)
		expect(Data:Get(player, { "Inventory", 2 })):toEqual({ Id = "Sword", Level = 3 })
		expect(Data:Set(player, { "Inventory", 4 }, { Id = "Axe" })):toBe(true) -- appending is fine
		expect(Data:Remove(player, "Inventory")):toEqual({ Id = "Axe" })
		expect(Data:Remove(player, "Inventory", 1)):toEqual({ Id = "Shield" })
		expect(data.Inventory):toEqual({ { Id = "Sword", Level = 3 }, { Id = "Bow" } })
		Data:Remove(player, "Inventory")
		Data:Remove(player, "Inventory")
		expect(Data:Remove(player, "Inventory")):toBeNil()
	end)

	it("raises an error for writes that would corrupt the data, and changes nothing", function()
		local Data, player, data = loaded()
		Data:Insert(player, "Inventory", { Id = "Sword" })
		Data:Insert(player, "Inventory", { Id = "Bow" })
		local before = deepCopy(data)

		local cases = {
			{
				"NaN",
				function()
					Data:Set(player, "Coins", 0 / 0)
				end,
			},
			{
				"infinite",
				function()
					Data:Set(player, "Coins", math.huge)
				end,
			},
			{
				"unsupported type Instance",
				function()
					Data:Set(player, "Coins", Instance.new("Folder"))
				end,
			},
			{
				"metatable",
				function()
					Data:Set(player, "Coins", setmetatable({}, {}))
				end,
			},
			{
				"mixes array indices",
				function()
					Data:Set(player, "Coins", { 1, x = 2 })
				end,
			},
			{
				'cannot reach Missing.Deep: "Missing" is missing',
				function()
					Data:Set(player, "Missing.Deep", 1)
				end,
			},
			{
				'"Music" is a boolean',
				function()
					Data:Set(player, "Settings.Music.Deep", 1)
				end,
			},
			{
				"past the end of the array",
				function()
					Data:Set(player, { "Inventory", 5 }, {})
				end,
			},
			{
				"would leave a hole",
				function()
					Data:Set(player, { "Inventory", 1 }, nil)
				end,
			},
			{
				"string key on an array",
				function()
					Data:Set(player, "Inventory.Name", "x")
				end,
			},
			{
				"numeric key on a dictionary",
				function()
					Data:Set(player, { "Settings", 1 }, "x")
				end,
			},
			{
				"reserved",
				function()
					Data:Set(player, "_Version", 99)
				end,
			},
			{
				"reserved",
				function()
					Data:Set(player, "_Claims.Code", 1)
				end,
			},
			{
				"not a number",
				function()
					Data:Increment(player, "Settings.Music", 1)
				end,
			},
			{
				"value is nil",
				function()
					Data:Increment(player, "Typo", 1)
				end,
			},
			{
				"delta must be a finite number",
				function()
					Data:Increment(player, "Coins", 0 / 0)
				end,
			},
			{
				"is a dictionary, not an array",
				function()
					Data:Insert(player, "Settings", 1)
				end,
			},
			{
				"a number, not an array",
				function()
					Data:Insert(player, "Coins", 1)
				end,
			},
			{
				"must not be nil",
				function()
					Data:Insert(player, "Inventory", nil)
				end,
			},
			{
				"out of range",
				function()
					Data:Insert(player, "Inventory", 1, 9)
				end,
			},
			{
				"out of range",
				function()
					Data:Remove(player, "Inventory", 9)
				end,
			},
			{
				"NaN",
				function()
					Data:Update(player, "Coins", function()
						return 0 / 0
					end)
				end,
			},
			{
				"empty string",
				function()
					Data:Set(player, "", 1)
				end,
			},
		}
		for _, case in cases do
			expect(case[2]):toThrow(case[1])
		end
		expect(data):toEqual(before)
	end)

	it("reports the error at the caller's line", function()
		local Data, player = loaded()
		local ok, err = pcall(function()
			Data:Set(player, "Coins", 0 / 0)
		end)
		expect(ok):toBe(false)
		expect(err):toContain("DataService.spec.luau")
	end)

	it("refuses to overflow a number to infinity", function()
		local Data, player, data = loaded()
		Data:Set(player, "Coins", 1e308)
		expect(function()
			Data:Increment(player, "Coins", 1e308)
		end):toThrow("can't be saved")
		expect(data.Coins):toBe(1e308)
	end)

	it("returns false or nil while the data isn't loaded", function()
		local Data = newData({ Template = template() }) -- never started
		local player = H.addPlayer()
		expect(Data:Get(player, "Level")):toBeNil()
		expect(Data:GetData(player)):toBeNil()
		expect(Data:GetProfile(player)):toBeNil()
		expect(Data:Set(player, "Level", 2)):toBe(false)
		expect(Data:Increment(player, "Coins", 1)):toBeNil()
		expect(Data:Update(player, "Level", function(v)
			return v
		end)):toBe(false)
		expect(Data:Insert(player, "Inventory", 1)):toBe(false)
		expect(Data:Remove(player, "Inventory")):toBeNil()
		expect(Data:ClaimOnce(player, "x")):toBe(false)
		expect(Data:HasClaimed(player, "x")):toBe(false)
	end)

	it("returns false after the player has left", function()
		local Data, player = loaded()
		H.removePlayer(player)
		H.wait()
		expect(Data:Set(player, "Level", 2)):toBe(false)
		expect(Data:Get(player, "Level")):toBeNil()
	end)
end)

describe("DataService.ClaimOnce", function()
	it("grants each key once, also after rejoining", function()
		local Data = newData({ Template = template() })
		Data:Start()
		local player = H.addPlayer("Claimer", 4001)
		Data:WaitForData(player, 10)
		expect(Data:ClaimOnce(player, "Code:LAUNCH")):toBe(true)
		expect(Data:ClaimOnce(player, "Code:LAUNCH")):toBe(false)
		expect(Data:HasClaimed(player, "Code:LAUNCH")):toBe(true)
		expect(Data:HasClaimed(player, "Code:OTHER")):toBe(false)
		expect(Data:ClaimOnce(player, "Code:OTHER")):toBe(true)
		H.removePlayer(player)
		H.wait(1)
		local again = H.addPlayer("Claimer", 4001)
		Data:WaitForData(again, 10)
		expect(Data:ClaimOnce(again, "Code:LAUNCH")):toBe(false)
		expect(Data:HasClaimed(again, "Code:OTHER")):toBe(true)
	end)

	it("rejects keys that can't be saved", function()
		local Data, player = loaded()
		expect(function()
			Data:ClaimOnce(player, "")
		end):toThrow("non-empty UTF-8 string")
		expect(function()
			Data:ClaimOnce(player, 5)
		end):toThrow("non-empty UTF-8 string")
	end)
end)

describe("DataService.OnChanged", function()
	it("fires for writes to the path, above it and below it", function()
		local Data, player = loaded()
		local music = {}
		local settings = {}
		Data:OnChanged("Settings.Music", function(who, value)
			expect(who):toBe(player)
			table.insert(music, value)
		end)
		Data:OnChanged("Settings", function(_, value)
			table.insert(settings, value.Music)
		end)
		Data:Set(player, "Settings.Music", false)
		Data:Set(player, "Settings", { Music = true, Volume = 1 })
		Data:Set(player, "Settings.Volume", 0.2) -- sibling: not Music
		Data:Set(player, "Coins", 5) -- unrelated
		expect(music):toEqual({ false, true })
		expect(settings):toEqual({ false, true, true })
	end)

	it("stops after Disconnect, even from inside a callback", function()
		local Data, player = loaded()
		local count = 0
		local connection
		connection = Data:OnChanged("Coins", function()
			count += 1
			connection:Disconnect()
		end)
		local other = 0
		Data:OnChanged("Coins", function()
			other += 1
		end)
		Data:Increment(player, "Coins", 1)
		Data:Increment(player, "Coins", 1)
		expect(count):toBe(1)
		expect(other):toBe(2)
		expect(connection.Connected):toBe(false)
	end)
end)

describe("DataService.ObservePlayers", function()
	it("calls back for loaded and future players", function()
		local Data, first = loaded()
		local seen = {}
		Data:ObservePlayers(function(player, data)
			expect(data).never:toBeNil()
			table.insert(seen, player)
			return nil
		end)
		expect(seen):toEqual({ first })
		local second = H.addPlayer()
		Data:WaitForData(second, 10)
		expect(seen):toEqual({ first, second })
	end)

	it("runs the cleanup before the final save so it can still write", function()
		local Data = newData({ Template = template() })
		Data:ObservePlayers(function(player)
			return function()
				Data:Set(player, "Coins", 99)
			end
		end)
		Data:Start()
		local player = H.addPlayer("Saver", 5001)
		Data:WaitForData(player, 10)
		H.removePlayer(player)
		H.wait(1)
		local data = Data:WaitForData(H.addPlayer("Saver", 5001), 10)
		expect(data.Coins):toBe(99)
	end)

	it("runs cleanups and stops calling back after Disconnect", function()
		local Data, player = loaded()
		local calls, cleaned = 0, 0
		local connection = Data:ObservePlayers(function()
			calls += 1
			return function()
				cleaned += 1
			end
		end)
		expect(calls):toBe(1)
		connection:Disconnect()
		expect(cleaned):toBe(1)
		Data:WaitForData(H.addPlayer(), 10)
		expect(calls):toBe(1)
		H.removePlayer(player)
		expect(cleaned):toBe(1)
	end)

	it("keeps going when one callback errors", function()
		local Data, player = loaded()
		local ok = false
		Data:ObservePlayers(function()
			error("observer bug")
		end)
		Data:ObservePlayers(function(who)
			ok = who == player
			return nil
		end)
		expect(ok):toBe(true)
		expect(H.warned("observer bug")):toBe(true)
	end)
end)

describe("DataService sessions", function()
	it("WaitForData returns nil after the timeout", function()
		local Data = newData({ Template = template() }) -- never started
		local player = H.addPlayer()
		local start = H.now()
		expect(Data:WaitForData(player, 2)):toBeNil()
		expect(H.now() - start >= 2):toBe(true)
	end)

	it("WaitForData returns nil when the player leaves first", function()
		local Data = newData({ Template = template() })
		local player = H.addPlayer()
		task.delay(1, H.removePlayer, player)
		expect(Data:WaitForData(player)):toBeNil()
	end)

	it("kicks the player when their session ends elsewhere", function()
		local Data, player = loaded()
		local cleaned = false
		Data:ObservePlayers(function()
			return function()
				cleaned = true
			end
		end)
		Data:GetProfile(player):EndSession()
		expect(Data:IsLoaded(player)):toBe(false)
		expect(cleaned):toBe(true)
		H.wait(0.1)
		expect(H.kickMessage(player)):toBe(SESSION_ENDED_KICK)
	end)

	it("Destroy ends every session and stops loading new players", function()
		local Data, player = loaded()
		local profile = Data:GetProfile(player)
		Data:Destroy()
		expect(profile:IsActive()):toBe(false)
		expect(Data:IsLoaded(player)):toBe(false)
		expect(H.kickMessage(player)):toBeNil()
		local late = H.addPlayer()
		H.wait(1)
		expect(Data:IsLoaded(late)):toBe(false)
	end)

	it("works the same with deferred signal behavior", function()
		H.signalBehavior = "Deferred"
		local Data = newData({ Template = template() })
		local observed = 0
		Data:ObservePlayers(function()
			observed += 1
			return nil
		end)
		Data:Start()
		local player = H.addPlayer("Deferred", 6001)
		Data:WaitForData(player, 10)
		Data:Set(player, "Level", 4)
		H.removePlayer(player)
		H.wait(1)
		local data = Data:WaitForData(H.addPlayer("Deferred", 6001), 10)
		expect(data.Level):toBe(4)
		expect(observed):toBe(2)
	end)
end)

describe("DataService configuration", function()
	it("rejects invalid configuration", function()
		expect(function()
			DataService.new({ Template = {} })
		end):toThrow("StoreName")
		expect(function()
			DataService.new({ StoreName = "X" })
		end):toThrow("Template must be a table")
		expect(function()
			DataService.new({ StoreName = "X", Template = { A = 0 / 0 } })
		end):toThrow("Template can't be saved")
		expect(function()
			DataService.new({ StoreName = "X", Template = { _Version = 1 } })
		end):toThrow("reserved key")
		expect(function()
			DataService.new({ StoreName = "X", Template = {}, Migrations = { 5 } })
		end):toThrow("must be a function")
		expect(function()
			DataService.new({ StoreName = "X", Template = {}, Replicate = { "_Claims" } })
		end):toThrow("reserved")
	end)

	it("RegisterKey adds defaults and only works before Start", function()
		local storeName = newStoreName()
		seed(storeName, 7001, { Level = 2 })
		local Data = newData({ StoreName = storeName, Template = { Level = 1 } })
		Data:RegisterKey("Pets", {})
		expect(function()
			Data:RegisterKey("Level", 1)
		end):toThrow("already in the template")
		expect(function()
			Data:RegisterKey("_Version", 1)
		end):toThrow("reserved")
		expect(function()
			Data:RegisterKey("Bad", 0 / 0)
		end):toThrow("can't be saved")
		expect(function()
			Data:RegisterKey("Nothing", nil)
		end):toThrow("can't be saved")
		Data:Start()
		expect(function()
			Data:RegisterKey("Late", 1)
		end):toThrow("before Start")
		local data = Data:WaitForData(H.addPlayer("Registered", 7001), 10)
		expect(data.Pets):toEqual({})
		expect(data.Level):toBe(2)
	end)

	it("warns about Replicate keys that are not in the template", function()
		local Data = newData({ Template = { Level = 1 }, Replicate = { "Levle" } })
		Data:Start()
		expect(H.warned('Replicate lists "Levle"')):toBe(true)
	end)
end)
