--!nocheck
local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local Workspace = game:GetService("Workspace")
local Interaction = require(ServerScriptService.NovaCoopServer.Interaction)

local CLIENT = "ReplicatedStorage.NovaCoop.Client.InteractionClient"

local function new(config)
	local interaction = Interaction.new(config)
	H.onCleanup(function()
		interaction:Destroy()
	end)
	return interaction
end

local function player(name, position)
	local created = H.addPlayer(name)
	H.spawnCharacter(created, position or { 0, 3, 4 })
	return created
end

local function rock(name)
	return H.part({ position = { 0, 0, 0 }, name = name or "Rock" })
end

local function record(interaction)
	local log = {}
	for _, name in { "Triggered", "Started", "Progressed", "Cancelled", "Rejected" } do
		interaction[name]:Connect(function(who, target, detail)
			table.insert(log, { name, if who then who.Name else nil, detail })
		end)
	end
	return log
end

local function kinds(log)
	local list = {}
	for _, entry in log do
		local text = entry[1]
		if type(entry[3]) == "string" then
			text ..= " " .. entry[3]
		end
		table.insert(list, text)
	end
	return list
end

local function press(who, prompt)
	H.triggerPrompt(who, prompt)
	H.wait(0.05)
end

local function command(who, ...)
	H.fireServer(who, ReplicatedStorage.NovaKitNet.NovaCoopInteract, ...)
	H.wait(0.05)
end

-- Reads properties as a client sees them (local changes belong to that client VM).
local function clientReader(client)
	local module = H.createModule(
		ReplicatedStorage,
		"PropertyProbe",
		[[
		return function(instance, property) return instance[property] end
	]]
	)
	H.onCleanup(function()
		module:Destroy()
	end)
	return client.require(module)
end

describe("Press", function()
	it("creates a prompt named after the Id and reports presses", function()
		local strike = new({ Id = "Strike", ActionText = "Strike", ObjectText = "Rocks" })
		local log = record(strike)
		local target = rock()
		local alice = player("Alice")
		strike:Attach(target)
		local prompt = target:FindFirstChild("Strike")
		expect(prompt.ClassName):toBe("ProximityPrompt")
		expect(prompt.ActionText):toBe("Strike")
		expect(prompt.ObjectText):toBe("Rocks")
		expect(prompt.HoldDuration):toBe(0)
		expect(target:GetAttribute("NovaInteraction_Strike")):toBe(true)
		press(alice, prompt)
		expect(log):toEqual({ { "Triggered", "Alice", { Kind = "Press" } } })
		strike:Detach(target)
		expect(target:FindFirstChild("Strike")):toBeNil()
		expect(target:GetAttribute("NovaInteraction_Strike")):toBeNil()
	end)

	it("uses your own prompt when it is named after the Id, and leaves it on Detach", function()
		local target = rock()
		local mine = Instance.new("ProximityPrompt")
		mine.Name = "Strike"
		mine.ActionText = "Bash"
		mine.Parent = target
		local strike = new({ Id = "Strike" })
		strike:Attach(target)
		expect(#target:GetChildren()):toBe(1)
		expect(mine.ActionText):toBe("Bash")
		expect(mine:HasTag("NovaInteraction")):toBe(true)
		strike:Detach(target)
		expect(mine.Parent):toBe(target)
		expect(mine:HasTag("NovaInteraction")):toBe(false)
		expect(mine:GetAttribute("NovaInteraction")):toBeNil()
	end)

	it("rejects players out of reach, dead, or refused by CanInteract", function()
		local strike = new({
			Id = "Strike",
			CanInteract = function(who)
				if who.Name == "Bob" then
					return false, "NeedsRocks"
				end
				return true
			end,
		})
		local log = record(strike)
		local target = rock()
		strike:Attach(target)
		local alice = player("Alice", { 0, 3, 40 })
		press(alice, target.Strike)
		H.moveCharacter(alice, { 0, 3, 4 })
		H.killCharacter(alice)
		press(alice, target.Strike)
		press(player("Bob"), target.Strike)
		expect(kinds(log)):toEqual({ "Rejected TooFar", "Rejected TooFar", "Rejected NeedsRocks" })
	end)

	it("applies player and target cooldowns", function()
		local strike = new({ Id = "Strike", Cooldown = 3, TargetCooldown = 1 })
		local log = record(strike)
		local target = rock()
		strike:Attach(target)
		local alice = player("Alice")
		local bob = player("Bob")
		press(alice, target.Strike)
		expect(target.Strike.Enabled):toBe(false) -- the target cools down for everyone
		expect(H.triggerPrompt(bob, target.Strike)):toBe(false)
		H.wait(1.1)
		expect(target.Strike.Enabled):toBe(true)
		press(bob, target.Strike)
		H.wait(1)
		press(alice, target.Strike) -- the target is ready again, but she is still cooling down
		H.wait(1)
		press(alice, target.Strike)
		expect(kinds(log)):toEqual({ "Triggered", "Triggered", "Rejected Cooldown", "Triggered" })
		expect(log[4][2]):toBe("Alice")
	end)

	it("can be turned off for everyone, one target, or one player", function()
		local strike = new({ Id = "Strike" })
		local log = record(strike)
		local first, second = rock("First"), rock("Second")
		strike:Attach(first)
		strike:Attach(second)
		local alice = player("Alice")
		strike:SetEnabled(false)
		expect(first.Strike.Enabled):toBe(false)
		expect(first:GetAttribute("NovaInteraction_Strike")):toBe(false)
		strike:SetEnabled(true)
		strike:SetTargetEnabled(first, false)
		expect(first.Strike.Enabled):toBe(false)
		expect(second.Strike.Enabled):toBe(true)
		strike:SetEnabledFor(alice, false)
		press(alice, second.Strike)
		strike:SetEnabledFor(alice, true)
		press(alice, second.Strike)
		expect(kinds(log)):toEqual({ "Rejected Disabled", "Triggered" })
	end)

	it("works with ClickDetectors", function()
		local strike = new({ Id = "Strike", Input = "Click" })
		local log = record(strike)
		local target = rock()
		strike:Attach(target)
		local detector = target:FindFirstChild("Strike")
		expect(detector.ClassName):toBe("ClickDetector")
		expect(detector:GetAttribute("NovaDistance")):toBe(32)
		H.click(player("Alice"), detector)
		H.wait(0.05)
		expect(kinds(log)):toEqual({ "Triggered" })
		strike:SetEnabled(false)
		expect(detector.MaxActivationDistance):toBe(0)
	end)

	it("follows a tag and detaches destroyed targets", function()
		local strike = new({ Id = "Strike" })
		local first = rock("First")
		first:AddTag("Rocks")
		strike:AttachTag("Rocks")
		local second = rock("Second")
		second:AddTag("Rocks")
		H.wait() -- tag and Destroying handlers may be deferred
		expect(#strike:GetTargets()):toBe(2)
		expect(second:FindFirstChild("Strike")):toBeTruthy()
		second:RemoveTag("Rocks")
		H.wait()
		expect(second:FindFirstChild("Strike")):toBeNil()
		first:Destroy()
		H.wait()
		expect(#strike:GetTargets()):toBe(0)
	end)

	it("rejects bad configs", function()
		expect(function()
			Interaction.new({ Id = "has space" })
		end):toThrow("Id must be")
		expect(function()
			Interaction.new({ Id = "Blow", Kind = "Hold", Input = "Click" })
		end):toThrow("Hold needs")
		expect(function()
			Interaction.new({ Id = "Bar", Kind = "Timing", Window = 0.5, WindowCenter = 0.9 })
		end):toThrow("window must fit")
		new({ Id = "Strike" })
		expect(function()
			Interaction.new({ Id = "Strike" })
		end):toThrow("already exists")
	end)
end)

describe("Hold", function()
	it("succeeds after a full prompt hold and cancels an early release", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Duration = 1 })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		expect(target.Blow.HoldDuration):toBe(1)
		local alice = player("Alice")
		H.holdPrompt(alice, target.Blow, 0.4)
		H.wait(0.05)
		H.holdPrompt(alice, target.Blow, 1.2)
		H.wait(0.6)
		expect(kinds(log)):toEqual({ "Started", "Cancelled Released", "Started", "Triggered" })
		expect(log[4][3].Kind):toBe("Hold")
		expect(log[4][3].Duration >= 0.9):toBe(true)
	end)

	it("refuses a prompt trigger that wasn't held long enough", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Duration = 2 })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		local alice = player("Alice")
		H.serverFire(target.Blow, "Triggered", alice) -- no hold at all: ignored
		H.serverFire(target.Blow, "PromptButtonHoldBegan", alice)
		H.wait(0.5)
		H.serverFire(target.Blow, "Triggered", alice)
		H.wait()
		expect(kinds(log)):toEqual({ "Started", "Rejected Invalid" })
	end)

	it("waits briefly for Triggered when a full hold's release arrives first", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Duration = 1 })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		local alice = player("Alice")
		H.serverFire(target.Blow, "PromptButtonHoldBegan", alice)
		H.wait(1)
		H.serverFire(target.Blow, "PromptButtonHoldEnded", alice)
		H.wait(0.1)
		H.serverFire(target.Blow, "Triggered", alice)
		H.wait()
		expect(kinds(log)):toEqual({ "Started", "Triggered" })
	end)

	it("times Remote holds on the server", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Input = "Remote", Duration = 1 })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		expect(#target:GetChildren()):toBe(0)
		local alice = player("Alice")
		local client = H.client(alice).require(CLIENT)
		client.BeginHold("Blow", target)
		H.wait(0.5)
		client.EndHold("Blow", target)
		H.wait(0.1)
		client.BeginHold("Blow", target)
		H.wait(1.1)
		client.BeginHold("Blow", target)
		H.wait(0.5)
		H.moveCharacter(alice, { 0, 3, 50 })
		H.wait(0.6)
		expect(kinds(log)):toEqual({
			"Started",
			"Cancelled Released",
			"Started",
			"Triggered",
			"Started",
			"Cancelled TooFar",
		})
	end)

	it("keeps an Exclusive target to one player at a time", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Input = "Remote", Duration = 1, Exclusive = true })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		local alice, bob = player("Alice"), player("Bob")
		command(alice, "Begin", "Blow", target)
		command(bob, "Begin", "Blow", target)
		expect(blow:GetUser(target)):toBe(alice)
		H.wait(1)
		command(bob, "Begin", "Blow", target)
		expect(kinds(log)):toEqual({ "Started", "Rejected Busy", "Triggered", "Started" })
		expect(blow:GetUser(target)):toBe(bob)
	end)

	it("cancels holds when the player leaves or the interaction is turned off", function()
		local blow = new({ Id = "Blow", Kind = "Hold", Input = "Remote", Duration = 5 })
		local log = record(blow)
		local target = rock()
		blow:Attach(target)
		local alice, bob = player("Alice"), player("Bob")
		command(alice, "Begin", "Blow", target)
		command(bob, "Begin", "Blow", target)
		H.removePlayer(alice)
		H.wait() -- PlayerRemoving handlers may be deferred
		blow:SetEnabledFor(bob, false)
		expect(kinds(log)):toEqual({ "Started", "Started", "Cancelled Left", "Cancelled Disabled" })
	end)
end)

describe("Repeat", function()
	it("counts presses, reports progress and expires when too slow", function()
		local crank = new({ Id = "Crank", Kind = "Repeat", Presses = 3, ResetAfter = 1, MinInterval = 0.1 })
		local log = record(crank)
		local target = rock()
		crank:Attach(target)
		local alice = player("Alice")
		press(alice, target.Crank)
		press(alice, target.Crank) -- 0.05 s later: too fast, ignored
		H.wait(0.1)
		press(alice, target.Crank)
		H.wait(1.1)
		press(alice, target.Crank)
		H.wait(0.2)
		press(alice, target.Crank)
		H.wait(0.2)
		press(alice, target.Crank)
		expect(kinds(log)):toEqual({
			"Started",
			"Progressed",
			"Progressed",
			"Cancelled Expired",
			"Started",
			"Progressed",
			"Progressed",
			"Triggered",
		})
		expect(log[3][3]):toBe(2 / 3)
		expect(log[8][3]):toEqual({ Kind = "Repeat", Presses = 3, Players = { alice } })
	end)

	it("fills one counter for everyone when Shared", function()
		local lift = new({ Id = "Lift", Kind = "Repeat", Presses = 4, Shared = true, Cooldown = 5 })
		local log = record(lift)
		local target = rock()
		lift:Attach(target)
		local alice, bob = player("Alice"), player("Bob")
		press(alice, target.Lift)
		press(bob, target.Lift)
		H.wait(0.1)
		press(alice, target.Lift)
		press(bob, target.Lift)
		local result = log[#log][3]
		expect(log[#log][1]):toBe("Triggered")
		expect(log[#log][2]):toBe("Bob")
		expect(result.Players):toEqual({ alice, bob })
		press(alice, target.Lift) -- every contributor cools down
		expect(kinds(log)[#log]):toBe("Rejected Cooldown")
	end)

	it("cancels a Shared counter with no player when it expires", function()
		local lift = new({ Id = "Lift", Kind = "Repeat", Presses = 4, Shared = true, ResetAfter = 0.5 })
		local log = record(lift)
		local target = rock()
		lift:Attach(target)
		press(player("Alice"), target.Lift)
		H.wait(0.6)
		expect(log[#log]):toEqual({ "Cancelled", nil, "Expired" })
	end)
end)

describe("Timing", function()
	local function setup(config)
		local settings = {
			Id = "Spark",
			Kind = "Timing",
			Motion = "Loop",
			Period = 1,
			Window = 0.2,
			Perfect = 0.06,
			Sweeps = 2,
		}
		for key, value in config or {} do
			settings[key] = value
		end
		local spark = new(settings)
		local log = record(spark)
		local target = rock()
		spark:Attach(target)
		local alice = player("Alice")
		local client = H.client(alice).require(CLIENT)
		local rounds = {}
		client.TimingStarted:Connect(function(round)
			table.insert(rounds, round)
		end)
		return spark, log, target, alice, client, rounds
	end

	local function waitUntilPosition(round, position)
		H.wait(round.StartAt + position * round.Period - Workspace:GetServerTimeNow())
	end

	it("starts a round from the prompt and judges the next press", function()
		local _, log, target, alice, client, rounds = setup()
		press(alice, target.Spark)
		expect(#rounds):toBe(1)
		local round = rounds[1]
		expect(round.Window):toBe(0.2)
		expect(client.GetRound("Spark", target)):toBe(round)
		waitUntilPosition(round, 0.5)
		expect(round:IsInWindow()):toBe(true)
		local results = {}
		client.Completed:Connect(function(_, _, result)
			table.insert(results, result)
		end)
		round:Press()
		H.wait(0.1)
		expect(kinds(log)):toEqual({ "Started", "Triggered" })
		expect(log[2][3].Grade):toBe("Perfect")
		expect(log[2][3].Accuracy > 0.9):toBe(true)
		expect(results[1].Grade):toBe("Perfect")
		expect(round.Active):toBe(false)
	end)

	it("grades Good, Missed and TimedOut rounds", function()
		local _, log, target, alice, _, rounds = setup()
		press(alice, target.Spark)
		waitUntilPosition(rounds[1], 0.57)
		rounds[1]:Press()
		H.wait(0.1)
		press(alice, target.Spark)
		waitUntilPosition(rounds[2], 0.2)
		rounds[2]:Press()
		H.wait(0.1)
		press(alice, target.Spark)
		H.wait(2.1)
		expect(kinds(log)):toEqual({
			"Started",
			"Triggered",
			"Started",
			"Cancelled Missed",
			"Started",
			"Cancelled TimedOut",
		})
		expect(log[2][3].Grade):toBe("Good")
	end)

	it("trusts a press's timestamp only up to MaxRewind", function()
		local _, log, target, alice, _, rounds = setup({ MaxRewind = 0.2 })
		press(alice, target.Spark)
		local round = rounds[1]
		waitUntilPosition(round, 0.9)
		-- claims it pressed at the centre, 0.4 s ago: judged 0.2 s ago instead (position 0.7)
		command(alice, "Press", "Spark", target, round.StartAt + 0.5)
		expect(kinds(log)):toEqual({ "Started", "Cancelled Missed" })
	end)

	it("ignores engine triggers without InteractionClient's timed press", function()
		local spark = new({ Id = "Spark", Kind = "Timing" })
		local log = record(spark)
		local target = rock()
		spark:Attach(target)
		press(player("Alice"), target.Spark)
		expect(log):toEqual({})
	end)
end)

describe("InteractionClient", function()
	it("hides prompts during the player's cooldown and while disabled for them", function()
		local strike = new({ Id = "Strike", Cooldown = 1 })
		local target = rock()
		strike:Attach(target)
		local alice, bob = player("Alice"), player("Bob")
		local aliceVM, bobVM = H.client(alice), H.client(bob)
		local client = aliceVM.require(CLIENT)
		bobVM.require(CLIENT)
		local readAlice = clientReader(aliceVM)
		local readBob = clientReader(bobVM)
		press(alice, target.Strike)
		expect(readAlice(target.Strike, "Enabled")):toBe(false)
		expect(readBob(target.Strike, "Enabled")):toBe(true)
		expect(client.CooldownLeft("Strike") > 0.8):toBe(true)
		expect(client.IsAvailable("Strike", target)):toBe(false)
		H.wait(1.1)
		expect(readAlice(target.Strike, "Enabled")):toBe(true)
		expect(client.IsAvailable("Strike", target)):toBe(true)

		strike:SetEnabledFor(alice, false)
		H.wait(0.05)
		expect(readAlice(target.Strike, "Enabled")):toBe(false)
		strike:SetEnabled(false)
		strike:SetEnabled(true) -- the server writes Enabled again: still hidden for her
		H.wait(0.05)
		expect(readAlice(target.Strike, "Enabled")):toBe(false)
		expect(readBob(target.Strike, "Enabled")):toBe(true)
		strike:SetEnabledFor(alice, true)
		H.wait(0.05)
		expect(readAlice(target.Strike, "Enabled")):toBe(true)
	end)

	it("forwards progress, completion and rejections to the player", function()
		local crank = new({ Id = "Crank", Kind = "Repeat", Presses = 2, Input = "Remote" })
		local target = rock()
		crank:Attach(target)
		local alice = player("Alice")
		local client = H.client(alice).require(CLIENT)
		local events = {}
		for _, name in { "Started", "Progressed", "Completed", "Rejected" } do
			client[name]:Connect(function(id, instance, detail)
				table.insert(events, { name, id, instance, detail })
			end)
		end
		client.Press("Crank", target)
		H.wait(0.2)
		client.Press("Crank", target)
		H.wait(0.1)
		H.moveCharacter(alice, { 0, 3, 60 })
		client.Press("Crank", target)
		H.wait(0.1)
		expect(events):toEqual({
			{ "Started", "Crank", target, { Presses = 2 } },
			{ "Progressed", "Crank", target, 0.5 },
			{ "Completed", "Crank", target, { Kind = "Repeat", Presses = 2, Players = { alice } } },
			{ "Rejected", "Crank", target, "TooFar" },
		})
	end)
end)
