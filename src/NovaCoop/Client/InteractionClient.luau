--!strict
--[[
	InteractionClient (client)

	The client half of Interaction: feedback events for your UI, input for Remote and Timing
	interactions, and hiding prompts this player can't use right now (their cooldown, or
	SetEnabledFor false). Require it once from a LocalScript, even if you only need the hiding.

		InteractionClient.Progressed:Connect(function(id, target, fraction)
			mashBar.Size = UDim2.fromScale(fraction, 1)
		end)
		InteractionClient.Completed:Connect(function(id, target, result)
			if id == "Strike" then playSparkEffect(target) end
		end)

		-- Timing: draw the round however you like
		InteractionClient.TimingStarted:Connect(function(round)
			timingGui.Enabled = true
			local zone = round.Window
			...
			RunService.RenderStepped:Connect(function()
				marker.Position = UDim2.fromScale(round:GetPosition(), 0.5)
			end)
		end)

		-- Remote input: your own buttons, keys or raycasts
		InteractionClient.Press("Crank", generator)
		InteractionClient.BeginHold("Blow", fireplace)
		InteractionClient.EndHold("Blow", fireplace)

	Timing interactions with Prompt or Click input are pressed for you when the player uses
	the prompt or clicks: don't also call Press for them. A round you draw yourself (a key
	or button) calls round:Press().
]]

local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage:WaitForChild("NovaKit")
local Net = require(NovaKit:WaitForChild("Net"))
local Signal = require(NovaKit:WaitForChild("Packages"):WaitForChild("Signal"))
local TimingMath = require(ReplicatedStorage:WaitForChild("NovaCoop"):WaitForChild("TimingMath"))

export type TimingRound = {
	Id: string,
	Target: Instance,
	StartAt: number,
	EndsAt: number,
	Period: number,
	Motion: TimingMath.Motion,
	WindowCenter: number,
	Window: number,
	Perfect: number,
	Sweeps: number,
	Active: boolean, -- false once judged, missed or timed out
	GetPosition: (self: TimingRound) -> number, -- marker position now, 0..1
	IsInWindow: (self: TimingRound) -> boolean,
	Press: (self: TimingRound) -> (),
}

local COMMAND_REMOTE = "NovaCoopInteract"
local EVENT_REMOTE = "NovaCoopInteractEvent"
local INPUT_TAG = "NovaInteraction"

local InteractionClient = {}

--[=[ (id, target, info). Hold info: { Duration, StartAt }; Repeat info: { Presses }. ]=]
InteractionClient.Started = Signal.new() :: Signal.Signal<string, Instance, { [string]: any }?>
--[=[ (id, target, fraction) for Repeat presses. ]=]
InteractionClient.Progressed = Signal.new() :: Signal.Signal<string, Instance, number>
--[=[ (id, target, result): the server's Result (Grade/Accuracy for Timing...). ]=]
InteractionClient.Completed = Signal.new() :: Signal.Signal<string, Instance, { [string]: any }>
--[=[ (id, target, reason): see Interaction for the reasons. ]=]
InteractionClient.Cancelled = Signal.new() :: Signal.Signal<string, Instance, string>
InteractionClient.Rejected = Signal.new() :: Signal.Signal<string, Instance, string>
InteractionClient.TimingStarted = Signal.new() :: Signal.Signal<TimingRound>

local cooldownUntil: { [string]: number } = {}
local disabled: { [string]: boolean } = {}
local rounds: { [string]: { [Instance]: TimingRound } } = {}

local function send(command: string, id: string, target: Instance)
	local sentAt = Workspace:GetServerTimeNow()
	task.spawn(function()
		Net.Event(COMMAND_REMOTE):FireServer(command, id, target, sentAt)
	end)
end

local function hiddenFor(id: string): boolean
	return disabled[id] == true or (cooldownUntil[id] or 0) > Workspace:GetServerTimeNow()
end

-- Shows or hides one prompt/detector for this player: visible when the server has it
-- enabled and this player has no reason not to use it.
local function apply(input: Instance)
	local id = input:GetAttribute("NovaInteraction")
	if type(id) ~= "string" then
		return
	end
	local visible = input:GetAttribute("NovaEnabled") == true and not hiddenFor(id)
	if input:IsA("ProximityPrompt") then
		if input.Enabled ~= visible then
			input.Enabled = visible
		end
	elseif input:IsA("ClickDetector") then
		local distance = input:GetAttribute("NovaDistance")
		local wanted = if visible and type(distance) == "number" then distance else 0
		if input.MaxActivationDistance ~= wanted then
			input.MaxActivationDistance = wanted
		end
	end
end

local function applyAll(id: string)
	for _, input in CollectionService:GetTagged(INPUT_TAG) do
		if input:GetAttribute("NovaInteraction") == id then
			apply(input)
		end
	end
end

local function endRound(id: string, target: Instance)
	local byTarget = rounds[id]
	local round = byTarget and byTarget[target]
	if byTarget and round then
		round.Active = false
		byTarget[target] = nil
	end
end

local function newRound(id: string, target: Instance, data: TimingMath.Round): TimingRound
	local round = {
		Id = id,
		Target = target,
		StartAt = data.StartAt,
		EndsAt = TimingMath.endsAt(data),
		Period = data.Period,
		Motion = data.Motion,
		WindowCenter = data.WindowCenter,
		Window = data.Window,
		Perfect = data.Perfect,
		Sweeps = data.Sweeps,
		Active = true,
	}
	function round.GetPosition(self: any): number
		return TimingMath.position(self, Workspace:GetServerTimeNow())
	end
	function round.IsInWindow(self: any): boolean
		local grade = TimingMath.judge(self, self:GetPosition())
		return grade ~= "Miss"
	end
	function round.Press(self: any)
		if self.Active then
			send("Press", self.Id, self.Target)
		end
	end
	return (round :: any) :: TimingRound
end

-- Server events ------------------------------------------------------------------------------

task.spawn(function()
	Net.Event(EVENT_REMOTE).OnClientEvent:Connect(function(kind: string, id: string, target: Instance?, detail: any)
		if kind == "Cooldown" then
			if type(detail) == "number" then
				cooldownUntil[id] = detail
				applyAll(id)
				task.delay(math.max(detail - Workspace:GetServerTimeNow(), 0) + 0.05, function()
					applyAll(id)
				end)
			end
			return
		elseif kind == "Enabled" then
			if detail == false then
				disabled[id] = true
			else
				disabled[id] = nil
			end
			applyAll(id)
			return
		end
		if target == nil then
			return
		end
		if kind == "Started" then
			InteractionClient.Started:Fire(id, target, detail)
		elseif kind == "Progressed" then
			InteractionClient.Progressed:Fire(id, target, detail)
		elseif kind == "Triggered" then
			endRound(id, target)
			InteractionClient.Completed:Fire(id, target, detail)
		elseif kind == "Cancelled" then
			endRound(id, target)
			InteractionClient.Cancelled:Fire(id, target, detail)
		elseif kind == "Rejected" then
			InteractionClient.Rejected:Fire(id, target, detail)
		elseif kind == "Timing" and type(detail) == "table" then
			endRound(id, target)
			local round = newRound(id, target, detail)
			local byTarget = rounds[id]
			if byTarget == nil then
				byTarget = {}
				rounds[id] = byTarget
			end
			byTarget[target] = round
			InteractionClient.TimingStarted:Fire(round)
		end
	end)
end)

-- Inputs ---------------------------------------------------------------------------------------

local tracked: { [Instance]: { RBXScriptConnection } } = {}

local function track(input: Instance)
	if tracked[input] then
		return
	end
	local connections = {
		input:GetAttributeChangedSignal("NovaEnabled"):Connect(function()
			apply(input)
		end),
		input:GetAttributeChangedSignal("NovaInteraction"):Connect(function()
			apply(input)
		end),
	}
	local function onUsed()
		local id = input:GetAttribute("NovaInteraction")
		local target = input.Parent
		if input:GetAttribute("NovaKind") == "Timing" and type(id) == "string" and target then
			send("Press", id, target)
		end
	end
	if input:IsA("ProximityPrompt") then
		-- the server re-enabling a prompt replaces this client's copy: hide it again if needed
		table.insert(
			connections,
			input:GetPropertyChangedSignal("Enabled"):Connect(function()
				apply(input)
			end)
		)
		table.insert(connections, input.Triggered:Connect(onUsed))
	elseif input:IsA("ClickDetector") then
		table.insert(
			connections,
			input:GetPropertyChangedSignal("MaxActivationDistance"):Connect(function()
				apply(input)
			end)
		)
		table.insert(connections, input.MouseClick:Connect(onUsed))
	end
	tracked[input] = connections
	apply(input)
end

local function untrack(input: Instance)
	local connections = tracked[input]
	if connections then
		tracked[input] = nil
		for _, connection in connections do
			connection:Disconnect()
		end
	end
end

CollectionService:GetInstanceAddedSignal(INPUT_TAG):Connect(track)
CollectionService:GetInstanceRemovedSignal(INPUT_TAG):Connect(untrack)
for _, input in CollectionService:GetTagged(INPUT_TAG) do
	track(input)
end

-- Public API -------------------------------------------------------------------------------

--[=[ Presses a Remote interaction, or a Timing one (starting or judging its round). ]=]
function InteractionClient.Press(id: string, target: Instance)
	send("Press", id, target)
end

--[=[ Starts holding a Hold interaction with Remote input. ]=]
function InteractionClient.BeginHold(id: string, target: Instance)
	send("Begin", id, target)
end

--[=[ Lets go of a Remote hold (before Duration: cancelled as "Released"). ]=]
function InteractionClient.EndHold(id: string, target: Instance)
	send("End", id, target)
end

--[=[ The running timing round on `target`, if any. ]=]
function InteractionClient.GetRound(id: string, target: Instance): TimingRound?
	local byTarget = rounds[id]
	return byTarget and byTarget[target]
end

--[=[ Seconds left on this player's cooldown for an interaction (0 when ready). ]=]
function InteractionClient.CooldownLeft(id: string): number
	return math.max((cooldownUntil[id] or 0) - Workspace:GetServerTimeNow(), 0)
end

--[=[
	True when this player can use the interaction on `target` now, as far as the client
	knows (enabled for everyone and for them, no cooldown). The server still decides.
]=]
function InteractionClient.IsAvailable(id: string, target: Instance): boolean
	return target:GetAttribute(`NovaInteraction_{id}`) == true and not hiddenFor(id)
end

return InteractionClient
