--!nocheck
-- Checks that the emulated engine behaves the way the other specs rely on.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

describe("harness", function()
	it("advances virtual time with task.wait and task.delay", function()
		local start = H.now()
		local fired = 0
		task.delay(1, function()
			fired += 1
		end)
		local elapsed = task.wait(2)
		expect(fired):toBe(1)
		expect(elapsed >= 2):toBe(true)
		expect(H.now() - start >= 2):toBe(true)
	end)

	it("runs deferred threads after the current one yields", function()
		local order = {}
		task.defer(function()
			table.insert(order, "deferred")
		end)
		table.insert(order, "body")
		task.wait()
		expect(order):toEqual({ "body", "deferred" })
	end)

	it("cancels delayed threads", function()
		local fired = false
		local thread = task.delay(0.5, function()
			fired = true
		end)
		task.cancel(thread)
		task.wait(1)
		expect(fired):toBe(false)
	end)

	it("reports typeof for instances, signals and connections", function()
		local folder = Instance.new("Folder")
		expect(typeof(folder)):toBe("Instance")
		expect(typeof(folder.ChildAdded)):toBe("RBXScriptSignal")
		local connection = folder.ChildAdded:Connect(function() end)
		expect(typeof(connection)):toBe("RBXScriptConnection")
		connection:Disconnect()
		expect(connection.Connected):toBe(false)
	end)

	it("adds and removes players", function()
		local added, removed = nil, nil
		local a = Players.PlayerAdded:Connect(function(player)
			added = player
		end)
		local b = Players.PlayerRemoving:Connect(function(player)
			removed = player
		end)
		local player = H.addPlayer("Alice")
		H.wait() -- handlers may be deferred
		expect(added):toBe(player)
		expect(#Players:GetPlayers()):toBe(1)
		H.removePlayer(player)
		H.wait()
		expect(removed):toBe(player)
		expect(player.Parent):toBeNil()
		a:Disconnect()
		b:Disconnect()
	end)

	it("answers IsServer/IsClient per context", function()
		expect(RunService:IsServer()):toBe(true)
		local player = H.addPlayer("Bob")
		local client = H.client(player)
		local probe = H.createModule(
			game:GetService("ReplicatedStorage"),
			"Probe",
			[[
			local RunService = game:GetService("RunService")
			return { server = RunService:IsServer(), client = RunService:IsClient(), localPlayer = game:GetService("Players").LocalPlayer }
		]]
		)
		local result = client.require(probe)
		expect(result.server):toBe(false)
		expect(result.client):toBe(true)
		expect(result.localPlayer):toBe(player)
		probe:Destroy()
	end)

	it("delivers remotes between server and client with latency and copies tables", function()
		local player = H.addPlayer("Carol")
		local client = H.client(player)
		local remote = Instance.new("RemoteEvent")
		remote.Name = "TestRemote"
		remote.Parent = game:GetService("ReplicatedStorage")
		H.onCleanup(function()
			remote:Destroy()
		end)
		local probe = H.createModule(
			game:GetService("ReplicatedStorage"),
			"Probe2",
			[[
			local remote = game:GetService("ReplicatedStorage"):WaitForChild("TestRemote")
			local received = {}
			remote.OnClientEvent:Connect(function(value)
				table.insert(received, value)
				remote:FireServer("ack", value.n)
			end)
			return received
		]]
		)
		H.onCleanup(function()
			probe:Destroy()
		end)
		local received = client.require(probe)
		local acks = {}
		remote.OnServerEvent:Connect(function(from, kind, n)
			table.insert(acks, { from = from, kind = kind, n = n })
		end)
		local sent = table.freeze({ n = 5 })
		remote:FireClient(player, sent)
		expect(#received):toBe(0) -- latency
		H.wait(0.1)
		expect(#received):toBe(1)
		expect(received[1].n):toBe(5)
		expect(received[1] == sent):toBe(false)
		expect(table.isfrozen(received[1])):toBe(false)
		expect(#acks):toBe(1)
		expect(acks[1].from):toBe(player)
		expect(acks[1].n):toBe(5)
	end)

	it("runs ProfileStore in offline mode", function()
		local ProfileStore = require(game:GetService("ServerScriptService").NovaKitServer.Packages.ProfileStore)
		H.wait(0.1)
		expect(ProfileStore.DataStoreState):toBe("NoAccess")
		local store = ProfileStore.New("HarnessStore", { Coins = 0 })
		local profile = store:StartSessionAsync("Key1")
		expect(profile).never:toBeNil()
		expect(profile.Data.Coins):toBe(0)
		profile.Data.Coins = 5
		profile:EndSession()
		H.wait(1)
		local again = store:StartSessionAsync("Key1")
		expect(again.Data.Coins):toBe(5)
		again:EndSession()
	end)
end)
