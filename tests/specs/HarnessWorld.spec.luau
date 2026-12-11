--!nocheck
-- Checks the parts of the harness added for NovaCoop: value types, parts and characters, tags,
-- engine events, client-local property changes and the TeleportService mock.

local CollectionService = game:GetService("CollectionService")
local TeleportService = game:GetService("TeleportService")
local Players = game:GetService("Players")

describe("Vector3 and CFrame", function()
	it("does vector arithmetic", function()
		local a = Vector3.new(1, 2, 3)
		local b = Vector3.new(4, 5, 6)
		expect(a + b == Vector3.new(5, 7, 9)):toBe(true)
		expect((b - a).Magnitude):toBeCloseTo(math.sqrt(27))
		expect(a * 2 == Vector3.new(2, 4, 6)):toBe(true)
		expect(a:Dot(b)):toBe(32)
		expect(typeof(a)):toBe("Vector3")
		expect(function()
			a.X = 5
		end):toThrow()
	end)

	it("transforms points with rotated frames", function()
		local cf = CFrame.new(10, 0, 0) * CFrame.Angles(0, math.pi / 2, 0)
		local world = cf * Vector3.new(0, 0, -1) -- one stud forward
		expect(world.X):toBeCloseTo(9)
		expect(world.Z):toBeCloseTo(0)
		local back = cf:PointToObjectSpace(world)
		expect(back.Z):toBeCloseTo(-1)
		expect(back.X):toBeCloseTo(0)
		local inverse = cf:Inverse() * cf
		expect(inverse.Position.Magnitude):toBeCloseTo(0)
	end)

	it("builds look-at frames", function()
		local cf = CFrame.lookAt(Vector3.new(0, 0, 0), Vector3.new(0, 0, -10))
		expect(cf.LookVector.Z):toBeCloseTo(-1)
		local side = CFrame.lookAt(Vector3.new(0, 0, 0), Vector3.new(5, 0, 0))
		expect(side.LookVector.X):toBeCloseTo(1)
	end)
end)

describe("parts and characters", function()
	it("keeps Position and CFrame in step", function()
		local part = H.part({ position = { 1, 2, 3 } })
		expect(part.Position == Vector3.new(1, 2, 3)):toBe(true)
		part.Position = Vector3.new(5, 5, 5)
		expect(part.CFrame.Position == Vector3.new(5, 5, 5)):toBe(true)
	end)

	it("spawns, moves and kills characters", function()
		local player = H.addPlayer("Mover")
		local character = H.spawnCharacter(player, { 0, 3, 0 })
		expect(player.Character):toBe(character)
		expect(Players:GetPlayerFromCharacter(character)):toBe(player)
		H.moveCharacter(player, { 10, 3, 0 })
		expect(character.HumanoidRootPart.Position.X):toBe(10)
		local died = false
		character.Humanoid.Died:Connect(function()
			died = true
		end)
		H.killCharacter(player)
		H.wait() -- engine event handlers may be deferred
		expect(died):toBe(true)
	end)

	it("destroys the character when the player leaves", function()
		local player = H.addPlayer("Leaver")
		local character = H.spawnCharacter(player)
		H.removePlayer(player)
		expect(character.Parent):toBeNil()
	end)
end)

describe("tags", function()
	it("reports tagged instances as they enter and leave the game", function()
		local added, removed = {}, {}
		CollectionService:GetInstanceAddedSignal("Thing"):Connect(function(instance)
			table.insert(added, instance)
		end)
		CollectionService:GetInstanceRemovedSignal("Thing"):Connect(function(instance)
			table.insert(removed, instance)
		end)
		local part = Instance.new("Part")
		part:AddTag("Thing")
		expect(#added):toBe(0) -- not in the game yet
		part.Parent = workspace
		H.wait() -- engine event handlers may be deferred
		expect(added[1]):toBe(part)
		expect(CollectionService:GetTagged("Thing")[1]):toBe(part)
		part:Destroy()
		H.wait()
		expect(removed[1]):toBe(part)
		expect(#CollectionService:GetTagged("Thing")):toBe(0)
	end)
end)

describe("engine events", function()
	it("delivers prompt triggers to the client at once and to the server after latency", function()
		H.latency = 0.2 -- longer than the frame waited for deferred handlers
		local player = H.addPlayer()
		local client = H.client(player)
		local other = H.client(H.addPlayer())
		local prompt = Instance.new("ProximityPrompt")
		prompt.Parent = H.part()
		local log = {}
		prompt.Triggered:Connect(function(who)
			table.insert(log, "server:" .. who.Name)
		end)
		local clientModule = H.createModule(
			game:GetService("ReplicatedStorage"),
			"PromptProbe",
			[[
			local log = {}
			workspace:GetChildren()[1].ProximityPrompt.Triggered:Connect(function(who)
				table.insert(log, who.Name)
			end)
			return log
		]]
		)
		local clientLog = client.require(clientModule)
		local otherLog = other.require(clientModule)
		H.triggerPrompt(player, prompt)
		H.wait()
		expect(#clientLog):toBe(1)
		expect(#log):toBe(0)
		H.wait(0.25)
		expect(log[1]):toBe("server:" .. player.Name)
		expect(#otherLog):toBe(0)
		clientModule:Destroy()
	end)

	it("only triggers a held prompt after its hold duration", function()
		local player = H.addPlayer()
		local prompt = Instance.new("ProximityPrompt")
		prompt.HoldDuration = 1
		prompt.Parent = H.part()
		local events = {}
		for _, name in { "PromptButtonHoldBegan", "Triggered", "PromptButtonHoldEnded" } do
			prompt[name]:Connect(function()
				table.insert(events, name)
			end)
		end
		H.holdPrompt(player, prompt, 0.5)
		H.wait(0.1)
		expect(events):toEqual({ "PromptButtonHoldBegan", "PromptButtonHoldEnded" })
		table.clear(events)
		H.holdPrompt(player, prompt, 1)
		H.wait(0.1)
		expect(events):toEqual({ "PromptButtonHoldBegan", "Triggered", "PromptButtonHoldEnded" })
	end)

	it("keeps client property changes local to that client", function()
		local player = H.addPlayer()
		local client = H.client(player)
		local prompt = Instance.new("ProximityPrompt")
		prompt.Parent = H.part()
		local module = H.createModule(
			game:GetService("ReplicatedStorage"),
			"Hider",
			[[
			return {
				hide = function(prompt) prompt.Enabled = false end,
				read = function(prompt) return prompt.Enabled end,
			}
		]]
		)
		local hider = client.require(module)
		hider.hide(prompt)
		expect(hider.read(prompt)):toBe(false)
		expect(prompt.Enabled):toBe(true) -- the server still sees it enabled
		prompt.Enabled = true -- a server write replaces the client's copy
		expect(hider.read(prompt)):toBe(true)
		module:Destroy()
	end)
end)

describe("TeleportService mock", function()
	it("teleports players into reserved servers by id", function()
		local player = H.addPlayer()
		local options = Instance.new("TeleportOptions")
		options.ReservedServerId = "abc"
		options:SetTeleportData({ Party = "x" })
		TeleportService:TeleportAsync(123, { player }, options)
		expect(H.teleport.log[1].serverId):toBe("abc")
		expect(H.teleport.log[1].data):toEqual({ Party = "x" })
		H.wait(1)
		expect(player.Parent):toBeNil()
	end)

	it("can fail the call or the teleport afterwards", function()
		local player = H.addPlayer()
		H.teleport.asyncErrors = 1
		expect(function()
			TeleportService:TeleportAsync(1, { player })
		end):toThrow("503")
		H.teleport.initFailures[player.UserId] = { result = "Flooded", count = 1 }
		local failed = nil
		TeleportService.TeleportInitFailed:Connect(function(who, result)
			failed = { who, result }
		end)
		TeleportService:TeleportAsync(1, { player })
		H.wait(1)
		expect(failed[1]):toBe(player)
		expect(failed[2]):toBe(Enum.TeleportResult.Flooded)
		expect(player.Parent):toBe(Players)
	end)

	it("returns join data", function()
		local player = H.addPlayer("Joiner", nil, { joinData = { TeleportData = { A = 1 }, SourcePlaceId = 5 } })
		expect(player:GetJoinData().TeleportData.A):toBe(1)
		expect(H.addPlayer():GetJoinData().TeleportData):toBeNil()
	end)
end)
