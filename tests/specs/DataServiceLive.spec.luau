--!nocheck
-- DataService on ProfileStore's real DataStore code: the server acts like a live server (not
-- Studio) and DataStores are the harness's in-memory ones, so sessions, saves, session locks
-- and BindToClose go through ProfileStore's DataStore path instead of its offline mock.
-- Must be set before ProfileStore is required.
H.isStudio = false
H.liveDataStores = true

local MessagingService = game:GetService("MessagingService")
local ServerScriptService = game:GetService("ServerScriptService")
local DataService = require(ServerScriptService.NovaKitServer.DataService)
local ProfileStore = require(ServerScriptService.NovaKitServer.Packages.ProfileStore)

local SESSION_ENDED_KICK = "Your data was opened on another server. Please rejoin."

local storeCount = 0
local function newData(config)
	storeCount += 1
	config.StoreName = `LiveSpec{storeCount}`
	local data = DataService.new(config)
	H.onCleanup(function()
		data:Destroy()
	end)
	return data, config.StoreName
end

local function saved(storeName, userId)
	return H.dataStoreValue(storeName, `Player_{userId}`)
end

describe("DataService with live DataStores", function()
	it("runs on ProfileStore's DataStore path, not its offline mock", function()
		expect(ProfileStore.DataStoreState):toBe("Access")
	end)

	it("saves when the player leaves and loads the saved data on the next join", function()
		local Data, store = newData({ Template = { Coins = 0, Inventory = {} }, Replicate = { "Coins" } })
		Data:Start()
		local player = H.addPlayer("Saver", 501)
		expect(Data:WaitForData(player, 10)).never:toBeNil()
		expect(saved(store, 501).MetaData.ActiveSession).never:toBeNil() -- session lock taken

		Data:Set(player, "Coins", 42)
		Data:Insert(player, "Inventory", { Id = "Sword" })
		H.removePlayer(player) -- in the same frame as the writes
		H.wait(2)

		local entry = saved(store, 501)
		expect(entry.Data.Coins):toBe(42)
		expect(entry.Data.Inventory):toEqual({ { Id = "Sword" } })
		expect(entry.Data._Version):toBe(0)
		expect(entry.MetaData.ActiveSession):toBeNil() -- session lock released
		expect(H.dataStoreUserIds(store, "Player_501")):toEqual({ 501 }) -- for GDPR erasure requests

		local again = H.addPlayer("Saver", 501)
		local data = Data:WaitForData(again, 10)
		expect(data.Coins):toBe(42)
		expect(data.Inventory):toEqual({ { Id = "Sword" } })
	end)

	it("auto-saves while the player is still in the game", function()
		local Data, store = newData({ Template = { Coins = 0 } })
		Data:Start()
		local player = H.addPlayer("Stayer", 502)
		Data:WaitForData(player, 10)
		Data:Set(player, "Coins", 7)
		H.wait(310) -- ProfileStore saves every active profile every 300 seconds
		expect(saved(store, 502).Data.Coins):toBe(7)
		expect(Data:IsLoaded(player)):toBe(true)
	end)

	it("migrates saved data and saves the migrated version", function()
		local first, store = newData({ Template = { Clicks = 0, Music = "on" } })
		first:Start()
		local player = H.addPlayer("Old", 503)
		first:WaitForData(player, 10)
		first:Set(player, "Clicks", 3)
		H.removePlayer(player)
		H.wait(2)
		first:Destroy()

		local second = DataService.new({
			StoreName = store,
			Template = { Clicks = 0, Music = true },
			Migrations = {
				function(data)
					data.Music = data.Music == "on"
				end,
			},
		})
		H.onCleanup(function()
			second:Destroy()
		end)
		second:Start()
		local returning = H.addPlayer("Old", 503)
		local data = second:WaitForData(returning, 10)
		expect(data.Music):toBe(true)
		expect(data.Clicks):toBe(3)
		H.removePlayer(returning)
		H.wait(2)
		expect(saved(store, 503).Data._Version):toBe(1)
		expect(saved(store, 503).Data.Music):toBe(true)
	end)

	it("saves cleanup writes and kicks the player when another server takes the session", function()
		local Data, store = newData({ Template = { Seconds = 0 } })
		Data:ObservePlayers(function(player)
			return function()
				Data:Set(player, "Seconds", 30) -- final value written while unloading
			end
		end)
		Data:Start()
		local player = H.addPlayer("Moved", 504)
		Data:WaitForData(player, 10)
		H.wait(7) -- ProfileStore reacts to at most one session message every 6 seconds

		-- What another server does when it starts a session for this key.
		local metaData = saved(store, 504).MetaData
		MessagingService:PublishAsync(`PS_{metaData.ActiveSession[3]}`, {
			LoadCount = metaData.SessionLoadCount,
			EndSession = true,
		})
		H.wait(2)

		expect(H.kickMessage(player)):toBe(SESSION_ENDED_KICK)
		expect(Data:IsLoaded(player)):toBe(false)
		local entry = saved(store, 504)
		expect(entry.Data.Seconds):toBe(30)
		expect(entry.MetaData.ActiveSession):toBeNil()
	end)

	-- Keep this last: once the server starts closing, ProfileStore starts no new sessions.
	it("saves cleanup writes and kicks nobody when the server shuts down", function()
		local Data, store = newData({ Template = { Seconds = 0 } })
		local cleanups = 0
		Data:ObservePlayers(function(player)
			return function()
				cleanups += 1
				Data:Set(player, "Seconds", 99)
			end
		end)
		Data:Start()
		local first = H.addPlayer("StayA", 505)
		local second = H.addPlayer("StayB", 506)
		Data:WaitForData(first, 10)
		Data:WaitForData(second, 10)

		H.closeGame() -- BindToClose: ProfileStore ends every session with a final save

		expect(cleanups):toBe(2)
		expect(H.kickMessage(first)):toBeNil()
		expect(H.kickMessage(second)):toBeNil()
		expect(saved(store, 505).Data.Seconds):toBe(99)
		expect(saved(store, 506).Data.Seconds):toBe(99)
		expect(saved(store, 505).MetaData.ActiveSession):toBeNil()
	end)
end)
