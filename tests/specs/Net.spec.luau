--!nocheck
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Net = require(ReplicatedStorage.NovaKit.Net)

local function listen(name, checks, options)
	local calls = {}
	local connection = Net.OnServerEvent(name, checks, function(player, ...)
		table.insert(calls, { player = player, args = table.pack(...) })
	end, options)
	H.onCleanup(function()
		connection:Disconnect()
	end)
	return calls
end

local function trackRejections()
	local rejected = {}
	local connection = Net.Rejected:Connect(function(player, name, reason)
		table.insert(rejected, { player = player, name = name, reason = reason })
	end)
	H.onCleanup(function()
		connection:Disconnect()
	end)
	return rejected
end

describe("Net remotes", function()
	it("creates remotes in ReplicatedStorage.NovaKitNet and reuses them", function()
		local remote = Net.Event("TestEvent")
		expect(remote.ClassName):toBe("RemoteEvent")
		expect(remote.Parent.Name):toBe("NovaKitNet")
		expect(remote.Parent.Parent):toBe(ReplicatedStorage)
		expect(Net.Event("TestEvent")):toBe(remote)
		expect(Net.Function("TestFunction").ClassName):toBe("RemoteFunction")
	end)

	it("refuses a name that already exists as another kind of remote", function()
		Net.Event("Taken")
		expect(function()
			Net.Function("Taken")
		end):toThrow("already exists as a RemoteEvent")
	end)

	it("client side waits for a remote the server creates later", function()
		local player = H.addPlayer()
		local client = H.client(player)
		local probe = H.createModule(
			ReplicatedStorage,
			"NetProbe",
			[[
			local Net = require(game:GetService("ReplicatedStorage").NovaKit.Net)
			local result = {}
			task.spawn(function()
				result.remote = Net.Event("CreatedLater")
			end)
			return result
		]]
		)
		H.onCleanup(function()
			probe:Destroy()
		end)
		local result = client.require(probe)
		H.wait(0.5)
		expect(result.remote):toBeNil()
		local remote = Net.Event("CreatedLater")
		H.wait(0.1)
		expect(result.remote):toBe(remote)
	end)

	it("server-only functions error on the client", function()
		local player = H.addPlayer()
		local client = H.client(player)
		local probe = H.createModule(
			ReplicatedStorage,
			"NetProbe2",
			[[
			local Net = require(game:GetService("ReplicatedStorage").NovaKit.Net)
			local ok, err = pcall(Net.OnServerEvent, "X", {}, function() end)
			return { ok = ok, err = err }
		]]
		)
		H.onCleanup(function()
			probe:Destroy()
		end)
		local result = client.require(probe)
		expect(result.ok):toBe(false)
		expect(result.err):toContain("server only")
	end)
end)

describe("Net.OnServerEvent", function()
	it("passes calls with valid arguments to the handler", function()
		local calls = listen("Buy", { "string", Net.Integer(1, 10) })
		local player = H.addPlayer()
		H.fireServer(player, Net.Event("Buy"), "Sword", 3)
		H.wait(0.1)
		expect(#calls):toBe(1)
		expect(calls[1].player):toBe(player)
		expect(calls[1].args[1]):toBe("Sword")
		expect(calls[1].args[2]):toBe(3)
	end)

	it("drops calls with bad arguments and reports them", function()
		local calls = listen("Buy2", { "string", Net.Integer(1, 10) })
		local rejected = trackRejections()
		local player = H.addPlayer()
		local remote = Net.Event("Buy2")
		local bad = {
			table.pack(nil, 3),
			table.pack("Sword", 11),
			table.pack("Sword", 2.5),
			table.pack("Sword", 0 / 0),
			table.pack("Sword", math.huge),
			table.pack("Sword", "3"),
			table.pack("Sword", 3, "extra"),
			table.pack("Sword"),
			table.pack(string.rep("x", 257), 1),
			table.pack("\255", 1),
			table.pack({}, 1),
		}
		for _, args in bad do
			H.fireServer(player, remote, table.unpack(args, 1, args.n))
		end
		H.fireServer(player, remote, string.rep("x", 256), 10) -- the longest allowed string
		H.wait(0.1)
		expect(#calls):toBe(1)
		expect(#rejected):toBe(#bad)
		for _, entry in rejected do
			expect(entry.reason):toBe("arguments")
			expect(entry.name):toBe("Buy2")
		end
		-- Studio logs the first drop per player only.
		local logged = 0
		for _, message in H.warnings do
			if string.find(message, "dropped Buy2", 1, true) then
				logged += 1
			end
		end
		expect(logged):toBe(1)
	end)

	it("supports optional values and the check helpers", function()
		local calls = listen("Options", {
			"integer?",
			Net.Optional(Net.OneOf({ "A", "B" })),
			Net.InstanceOf("BasePart"),
			Net.Number(0, 1),
			Net.String(3),
		})
		local rejected = trackRejections()
		local player = H.addPlayer()
		local remote = Net.Event("Options")
		local part = Instance.new("Part")
		H.fireServer(player, remote, nil, nil, part, 0.5, "abc")
		H.fireServer(player, remote, 4, "B", part, 1, "")
		H.fireServer(player, remote, 4, "C", part, 1, "") -- not one of A/B
		H.fireServer(player, remote, 4, "A", Instance.new("Folder"), 1, "") -- not a BasePart
		H.fireServer(player, remote, 4, "A", part, 1.5, "") -- above max
		H.fireServer(player, remote, 4, "A", part, 1, "abcd") -- too long
		H.wait(0.1)
		expect(#calls):toBe(2)
		expect(calls[1].args[3]):toBe(part)
		expect(#rejected):toBe(4)
	end)

	it("rate limits each player separately", function()
		local calls = listen("Spam", {}, { RateLimit = 2 })
		local rejected = trackRejections()
		local alice = H.addPlayer("Alice")
		local bob = H.addPlayer("Bob")
		local remote = Net.Event("Spam")
		for _ = 1, 5 do
			H.fireServer(alice, remote)
		end
		H.fireServer(bob, remote)
		H.fireServer(bob, remote)
		H.wait(0.1)
		expect(#calls):toBe(4) -- 2 from each
		expect(#rejected):toBe(3)
		expect(rejected[1].reason):toBe("rate")
		expect(rejected[1].player):toBe(alice)

		H.wait(3) -- the bucket refills at 2 per second, but never above the burst size (2)
		for _ = 1, 3 do
			H.fireServer(alice, remote)
		end
		H.wait(0.1)
		expect(#calls):toBe(6)
	end)

	it("rejects NaN and infinity for number checks", function()
		local calls = listen("Numbers", { "number", "integer" })
		local player = H.addPlayer()
		local remote = Net.Event("Numbers")
		H.fireServer(player, remote, 0 / 0, 1)
		H.fireServer(player, remote, math.huge, 1)
		H.fireServer(player, remote, -math.huge, 1)
		H.fireServer(player, remote, 1, 0 / 0)
		H.fireServer(player, remote, 1.5, 2)
		H.wait(0.1)
		expect(#calls):toBe(1)
		expect(calls[1].args[1]):toBe(1.5)
	end)

	it("lets Burst differ from the rate", function()
		local calls = listen("Bursty", {}, { RateLimit = 1, Burst = 5 })
		local player = H.addPlayer()
		for _ = 1, 8 do
			H.fireServer(player, Net.Event("Bursty"))
		end
		H.wait(0.1)
		expect(#calls):toBe(5)
	end)

	it("rejects unknown check names when connecting", function()
		expect(function()
			Net.OnServerEvent("Typo", { "strng" }, function() end)
		end):toThrow('unknown check "strng"')
	end)
end)

describe("Net.OnServerInvoke", function()
	it("returns the handler's results", function()
		Net.OnServerInvoke("Add", { "number", "number" }, function(_player, a, b)
			return a + b, "ok"
		end)
		local player = H.addPlayer()
		local sum, status = H.invokeServer(player, Net.Function("Add"), 2, 3)
		expect(sum):toBe(5)
		expect(status):toBe("ok")
	end)

	it("returns nil for rejected calls", function()
		local rejected = trackRejections()
		local player = H.addPlayer()
		expect(H.invokeServer(player, Net.Function("Add"), 2, "x")):toBeNil()
		expect(rejected[1].reason):toBe("arguments")
	end)

	it("returns nil when the handler errors and only logs the error on the server", function()
		Net.OnServerInvoke("Fails", {}, function()
			error("internal detail")
		end)
		local player = H.addPlayer()
		expect(H.invokeServer(player, Net.Function("Fails"))):toBeNil()
		expect(H.warned("Fails handler error")):toBe(true)
		expect(H.warned("internal detail")):toBe(true)
	end)
end)
