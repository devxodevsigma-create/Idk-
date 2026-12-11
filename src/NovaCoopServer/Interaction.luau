--!strict
--[[
	Interaction

	One way of using things in the world (strike the rocks, blow on the embers, crank the
	generator), attached to as many objects as you like. The server checks every use (reach,
	cooldowns, who is busy, your own rules) and tells you when one succeeds.

		local Strike = Interaction.new({
			Id = "Strike",
			Kind = "Repeat",
			Presses = 5,
			ActionText = "Strike",
		})
		Strike:AttachTag("Rocks") -- every instance tagged "Rocks", now and later
		Strike.Triggered:Connect(function(player, target, result)
			progression:AddStat("Sparks", 1, player)
		end)

	Kinds
	  Press   one press.
	  Hold    hold for Duration seconds. With a prompt, Roblox shows its hold ring
	          (HoldDuration is set for you) and the server checks how long it was held;
	          with Remote input (InteractionClient.BeginHold/EndHold) the server times it.
	  Repeat  Presses presses, each within ResetAfter seconds of the previous one.
	          Shared = true makes the whole party fill one counter.
	  Timing  press while a moving marker is inside a window (see TimingMath). The first
	          press starts a round, the next is judged. Needs InteractionClient on the
	          client: it sends each press with its time, so latency doesn't spoil timing.

	Input
	  Prompt  a ProximityPrompt in the target: the child prompt named after the Id if there
	          is one (make and style your own), otherwise one is created.
	  Click   a ClickDetector in the target, found or created the same way (not for Hold).
	  Remote  no engine object: your client code calls InteractionClient.Press, BeginHold
	          and EndHold (custom buttons, keybinds, raycasts).

	Signals
	  Triggered(player, target, result)  success; result describes it (see Result)
	  Started(player, target)            a hold, repeat or timing round began
	  Progressed(player, target, 0..1)   a counted Repeat press
	  Cancelled(player?, target, reason) an interaction in progress ended without success
	                                     (player is nil for a Shared repeat)
	  Rejected(player, target, reason)   a use that wasn't allowed
	The same events reach the player's InteractionClient (everyone's, for Shared repeats).

	Cancelled reasons: "Released" (hold let go early), "Expired" (repeat too slow),
	"Missed" and "TimedOut" (timing), "TooFar" (walked away or died), "Disabled", "Left"
	(player left or the target was detached), "Cancelled" (you called Cancel).
	Rejected reasons: "Disabled", "TooFar", "Cooldown", "Busy", "Invalid" (a hold that
	wasn't held long enough), or the reason your CanInteract returned ("Denied" if none).
]]

local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local NovaKit = ReplicatedStorage.NovaKit
local Net = require(NovaKit.Net)
local Signal = require(NovaKit.Packages.Signal)

local TimingMath = require(ReplicatedStorage.NovaCoop.TimingMath)
local World = require(ReplicatedStorage.NovaCoop.World)

export type Kind = "Press" | "Hold" | "Repeat" | "Timing"
export type Input = "Prompt" | "Click" | "Remote"

export type Result = {
	Kind: Kind,
	Duration: number?, -- Hold: seconds held
	Presses: number?, -- Repeat: presses counted
	Players: { Player }?, -- Repeat: everyone who pressed (more than one for Shared)
	Grade: TimingMath.Grade?, -- Timing: "Perfect" or "Good"
	Accuracy: number?, -- Timing: 1 at the window's centre, 0 at its edge
}

export type Config = {
	Id: string, -- unique; letters, digits and _ (it names the prompt and an attribute)
	Kind: Kind?, -- default "Press"
	Input: Input?, -- default "Prompt"

	ActionText: string?, -- prompt texts and key, applied when given
	ObjectText: string?,
	KeyCode: Enum.KeyCode?,

	MaxDistance: number?, -- reach checked by the server, in studs from the character
	-- (default: the prompt's or detector's activation distance + 4; 12 for Remote)
	Cooldown: number?, -- seconds before the same player can use it again (default 0)
	TargetCooldown: number?, -- seconds before anyone can use the same target again (default 0)
	Exclusive: boolean?, -- one player at a time per target (default false)
	CanInteract: ((player: Player, target: Instance) -> (boolean, string?))?, -- your rules

	Duration: number?, -- Hold: seconds (default 1)

	Presses: number?, -- Repeat: presses needed (default 5)
	ResetAfter: number?, -- Repeat: progress is lost after this long without a press (default 1.5)
	MinInterval: number?, -- Repeat: presses closer together are ignored (default 0.05)
	Shared: boolean?, -- Repeat: one counter for everyone (default false)

	Period: number?, -- Timing: seconds per sweep (default 1.2)
	Motion: TimingMath.Motion?, -- Timing: "PingPong" (default) or "Loop"
	Window: number?, -- Timing: good zone width, fraction of the bar (default 0.25)
	Perfect: number?, -- Timing: perfect zone width inside it (default 0.08)
	WindowCenter: number?, -- Timing: where the window sits on the bar (default 0.5)
	Sweeps: number?, -- Timing: sweeps before the round runs out (default 3)
	MaxRewind: number?, -- Timing: how far back a press's own timestamp is trusted (default 0.35 s)
}

type Settings = {
	Id: string,
	Kind: Kind,
	Input: Input,
	ActionText: string?,
	ObjectText: string?,
	KeyCode: Enum.KeyCode?,
	MaxDistance: number?,
	Cooldown: number,
	TargetCooldown: number,
	Exclusive: boolean,
	CanInteract: ((Player, Instance) -> (boolean, string?))?,
	Duration: number,
	Presses: number,
	ResetAfter: number,
	MinInterval: number,
	Shared: boolean,
	Timing: TimingMath.Round,
	MaxRewind: number,
}

type Activity = {
	Player: Player?, -- nil for a Shared repeat
	StartedAt: number,
	Count: number,
	LastPress: number,
	Players: { Player },
	Timer: thread?,
	Round: TimingMath.Round?,
}

type Target = {
	Instance: Instance,
	Input: Instance?, -- the prompt or detector
	Created: boolean, -- we made the input (and remove it on Detach)
	Enabled: boolean,
	Reach: number,
	Distance: number, -- a detector's own activation distance
	CooldownUntil: number,
	CooldownTimer: thread?,
	User: Player?, -- who is mid-interaction (for Exclusive)
	Activities: { [any]: Activity }, -- by player, or SHARED
	Connections: { RBXScriptConnection },
}

local COMMAND_REMOTE = "NovaCoopInteract"
local EVENT_REMOTE = "NovaCoopInteractEvent"
local INPUT_TAG = "NovaInteraction"
local SHARED = "Shared"
local REACH_SLACK = 4 -- studs added to an engine activation distance for latency and big parts
local REMOTE_REACH = 12
local HOLD_TOLERANCE = 0.25 -- seconds a prompt hold may arrive early (network jitter)
local RELEASE_GRACE = 0.5 -- seconds to wait for Triggered after a full hold was released

local Interaction = {}
Interaction.__index = Interaction

type Fields = {
	Id: string,
	Kind: Kind,

	Triggered: Signal.Signal<Player, Instance, Result>,
	Started: Signal.Signal<Player, Instance>,
	Progressed: Signal.Signal<Player, Instance, number>,
	Cancelled: Signal.Signal<Player?, Instance, string>,
	Rejected: Signal.Signal<Player, Instance, string>,

	_settings: Settings,
	_enabled: boolean,
	_targets: { [Instance]: Target },
	_disabledFor: { [Player]: boolean },
	_cooldownUntil: { [Player]: number },
	_tags: { [string]: { RBXScriptConnection } },
	_connections: { RBXScriptConnection },
	_destroyed: boolean,
}

export type Interaction = typeof(setmetatable({} :: Fields, Interaction))

local registry: { [string]: Interaction } = {}
local listening = false

local function now(): number
	return Workspace:GetServerTimeNow()
end

local function cancel(thread: thread?)
	if thread and coroutine.status(thread) == "suspended" then
		task.cancel(thread)
	end
end

local function nonNegative(value: number?, default: number, name: string): number
	local result = if value == nil then default else value
	assert(
		type(result) == "number" and result >= 0 and result < math.huge,
		`[NovaCoop.Interaction] {name} must be >= 0`
	)
	return result
end

local function resolve(config: Config): Settings
	assert(type(config) == "table", "[NovaCoop.Interaction] expected a config table")
	local id = config.Id
	assert(
		type(id) == "string" and #id > 0 and #id <= 50 and string.match(id, "^[%w_]+$") ~= nil,
		"[NovaCoop.Interaction] Id must be 1-50 letters, digits or underscores"
	)
	local kind: Kind = config.Kind or "Press"
	assert(
		kind == "Press" or kind == "Hold" or kind == "Repeat" or kind == "Timing",
		`[NovaCoop.Interaction] {id}: Kind must be "Press", "Hold", "Repeat" or "Timing"`
	)
	local input: Input = config.Input or "Prompt"
	assert(
		input == "Prompt" or input == "Click" or input == "Remote",
		`[NovaCoop.Interaction] {id}: Input must be "Prompt", "Click" or "Remote"`
	)
	assert(
		not (kind == "Hold" and input == "Click"),
		`[NovaCoop.Interaction] {id}: Hold needs Input "Prompt" or "Remote" (ClickDetectors only report finished clicks)`
	)
	local settings: Settings = {
		Id = id,
		Kind = kind,
		Input = input,
		ActionText = config.ActionText,
		ObjectText = config.ObjectText,
		KeyCode = config.KeyCode,
		MaxDistance = config.MaxDistance,
		Cooldown = nonNegative(config.Cooldown, 0, "Cooldown"),
		TargetCooldown = nonNegative(config.TargetCooldown, 0, "TargetCooldown"),
		Exclusive = config.Exclusive == true,
		CanInteract = config.CanInteract,
		Duration = nonNegative(config.Duration, 1, "Duration"),
		Presses = config.Presses or 5,
		ResetAfter = nonNegative(config.ResetAfter, 1.5, "ResetAfter"),
		MinInterval = nonNegative(config.MinInterval, 0.05, "MinInterval"),
		Shared = config.Shared == true,
		Timing = {
			StartAt = 0,
			Period = config.Period or 1.2,
			Motion = config.Motion or "PingPong",
			WindowCenter = config.WindowCenter or 0.5,
			Window = config.Window or 0.25,
			Perfect = config.Perfect or 0.08,
			Sweeps = config.Sweeps or 3,
		},
		MaxRewind = nonNegative(config.MaxRewind, 0.35, "MaxRewind"),
	}
	assert(settings.Duration > 0, `[NovaCoop.Interaction] {id}: Duration must be positive`)
	assert(settings.ResetAfter > 0, `[NovaCoop.Interaction] {id}: ResetAfter must be positive`)
	assert(
		settings.Presses >= 1 and settings.Presses % 1 == 0,
		`[NovaCoop.Interaction] {id}: Presses must be a whole number >= 1`
	)
	if kind == "Timing" then
		TimingMath.validate(settings.Timing)
	end
	return settings
end

-- Client messages ------------------------------------------------------------------------------

local function send(player: Player, kind: string, id: string, target: Instance?, detail: any?)
	if player.Parent == Players then
		Net.Event(EVENT_REMOTE):FireClient(player, kind, id, target, detail)
	end
end

-- Sends to the activity's player, or to everyone for a Shared repeat.
local function sendActivity(activity: Activity, kind: string, id: string, target: Instance, detail: any?)
	local player = activity.Player
	if player then
		send(player, kind, id, target, detail)
	else
		Net.Event(EVENT_REMOTE):FireAllClients(kind, id, target, detail)
	end
end

-- Checks ---------------------------------------------------------------------------------------

local function availableFor(self: Interaction, target: Target, player: Player): boolean
	return self._enabled and target.Enabled and not self._disabledFor[player]
end

local function reachable(target: Target, player: Player): boolean
	local root = World.rootPart(player)
	if root == nil then
		return false
	end
	local distance = World.distanceTo(root.Position, target.Instance)
	return distance ~= nil and distance <= target.Reach
end

-- Everything a new use must pass.
local function canStart(self: Interaction, target: Target, player: Player): (boolean, string?)
	if not availableFor(self, target, player) then
		return false, "Disabled"
	end
	if not reachable(target, player) then
		return false, "TooFar"
	end
	local time = now()
	if (self._cooldownUntil[player] or 0) > time or target.CooldownUntil > time then
		return false, "Cooldown"
	end
	if self._settings.Exclusive and target.User and target.User ~= player then
		return false, "Busy"
	end
	local rule = self._settings.CanInteract
	if rule then
		local ok, allowed, reason = pcall(rule, player, target.Instance)
		if not ok then
			warn(`[NovaCoop.Interaction] {self.Id}: CanInteract errored: {allowed}`)
			return false, "Denied"
		end
		if not allowed then
			return false, if type(reason) == "string" then reason else "Denied"
		end
	end
	return true, nil
end

-- What an interaction in progress must keep passing.
local function canContinue(self: Interaction, target: Target, player: Player): (boolean, string?)
	if not availableFor(self, target, player) then
		return false, "Disabled"
	end
	if not reachable(target, player) then
		return false, "TooFar"
	end
	return true, nil
end

local function reject(self: Interaction, target: Target, player: Player, reason: string)
	send(player, "Rejected", self.Id, target.Instance, reason)
	self.Rejected:Fire(player, target.Instance, reason)
end

-- Inputs ---------------------------------------------------------------------------------------

local function attributeName(self: Interaction): string
	return `NovaInteraction_{self.Id}`
end

-- Applies the enabled state everyone shares (per-player hiding is InteractionClient's job).
local function refreshInput(self: Interaction, target: Target)
	local on = self._enabled and target.Enabled and target.CooldownUntil <= now()
	target.Instance:SetAttribute(attributeName(self), on)
	local input = target.Input
	if input == nil then
		return
	end
	input:SetAttribute("NovaEnabled", on)
	if input:IsA("ProximityPrompt") then
		input.Enabled = on
	elseif input:IsA("ClickDetector") then
		input.MaxActivationDistance = if on then target.Distance else 0
	end
end

-- Activities -----------------------------------------------------------------------------------

local function startActivity(target: Target, key: any, player: Player?): Activity
	local activity: Activity = {
		Player = player,
		StartedAt = now(),
		Count = 0,
		LastPress = 0,
		Players = {},
		Timer = nil,
		Round = nil,
	}
	target.Activities[key] = activity
	if player then
		target.User = player
	end
	return activity
end

local function endActivity(target: Target, key: any): Activity?
	local activity = target.Activities[key]
	if activity == nil then
		return nil
	end
	target.Activities[key] = nil
	cancel(activity.Timer)
	activity.Timer = nil
	if activity.Player and target.User == activity.Player then
		target.User = nil
	end
	return activity
end

local function cancelActivity(self: Interaction, target: Target, key: any, reason: string)
	local activity = endActivity(target, key)
	if activity then
		sendActivity(activity, "Cancelled", self.Id, target.Instance, reason)
		self.Cancelled:Fire(activity.Player, target.Instance, reason)
	end
end

local function succeed(self: Interaction, target: Target, key: any, player: Player, result: Result)
	local activity = if key ~= nil then endActivity(target, key) else nil
	local settings = self._settings
	local time = now()
	if settings.Cooldown > 0 then
		local users: { Player } = result.Players or { player }
		for _, user in users do
			self._cooldownUntil[user] = time + settings.Cooldown
			send(user, "Cooldown", self.Id, nil, time + settings.Cooldown)
		end
	end
	if settings.TargetCooldown > 0 then
		target.CooldownUntil = time + settings.TargetCooldown
		refreshInput(self, target)
		cancel(target.CooldownTimer)
		target.CooldownTimer = task.delay(settings.TargetCooldown, function()
			target.CooldownTimer = nil
			if self._targets[target.Instance] == target then
				refreshInput(self, target)
			end
		end)
	end
	if activity and activity.Player == nil then
		sendActivity(activity, "Triggered", self.Id, target.Instance, result)
	else
		send(player, "Triggered", self.Id, target.Instance, result)
	end
	self.Triggered:Fire(player, target.Instance, result)
end

-- Kinds ----------------------------------------------------------------------------------------

local function press(self: Interaction, target: Target, player: Player)
	local ok, reason = canStart(self, target, player)
	if not ok then
		reject(self, target, player, reason or "Denied")
		return
	end
	succeed(self, target, nil, player, { Kind = "Press" })
end

local function holdBegan(self: Interaction, target: Target, player: Player)
	if target.Activities[player] then
		return
	end
	local ok, reason = canStart(self, target, player)
	if not ok then
		reject(self, target, player, reason or "Denied")
		return
	end
	local settings = self._settings
	local activity = startActivity(target, player, player)
	send(player, "Started", self.Id, target.Instance, { Duration = settings.Duration, StartAt = activity.StartedAt })
	self.Started:Fire(player, target.Instance)
	if settings.Input == "Remote" then
		activity.Timer = task.delay(settings.Duration, function()
			activity.Timer = nil
			if target.Activities[player] ~= activity then
				return
			end
			local fine, why = canContinue(self, target, player)
			if fine then
				succeed(self, target, player, player, { Kind = "Hold", Duration = now() - activity.StartedAt })
			else
				cancelActivity(self, target, player, why or "Cancelled")
			end
		end)
	end
end

-- A prompt reports a finished hold.
local function holdTriggered(self: Interaction, target: Target, player: Player)
	local activity = target.Activities[player]
	if activity == nil then
		return -- the start was refused (the player was told), or never happened
	end
	local held = now() - activity.StartedAt
	if held < self._settings.Duration - HOLD_TOLERANCE then
		endActivity(target, player)
		reject(self, target, player, "Invalid")
		return
	end
	local fine, why = canContinue(self, target, player)
	if not fine then
		cancelActivity(self, target, player, why or "Cancelled")
		return
	end
	succeed(self, target, player, player, { Kind = "Hold", Duration = held })
end

local function holdEnded(self: Interaction, target: Target, player: Player)
	local activity = target.Activities[player]
	if activity == nil then
		return
	end
	local held = now() - activity.StartedAt
	if self._settings.Input == "Prompt" and held >= self._settings.Duration - HOLD_TOLERANCE then
		-- A full hold: the prompt's Triggered may arrive right after this.
		if activity.Timer == nil then
			activity.Timer = task.delay(RELEASE_GRACE, function()
				activity.Timer = nil
				if target.Activities[player] == activity then
					cancelActivity(self, target, player, "Released")
				end
			end)
		end
		return
	end
	cancelActivity(self, target, player, "Released")
end

local function repeatPress(self: Interaction, target: Target, player: Player)
	local settings = self._settings
	local key: any = if settings.Shared then SHARED else player
	local activity = target.Activities[key]
	local time = now()
	if activity == nil or (settings.Shared and table.find(activity.Players, player) == nil) then
		local ok, reason = canStart(self, target, player)
		if not ok then
			reject(self, target, player, reason or "Denied")
			return
		end
	else
		local ok, reason = canContinue(self, target, player)
		if not ok then
			reject(self, target, player, reason or "Denied")
			return
		end
		if time - activity.LastPress < settings.MinInterval then
			return
		end
	end
	if activity == nil then
		activity = startActivity(target, key, if settings.Shared then nil else player)
		sendActivity(activity, "Started", self.Id, target.Instance, { Presses = settings.Presses })
		self.Started:Fire(player, target.Instance)
	end
	local current = activity :: Activity
	current.Count += 1
	current.LastPress = time
	if table.find(current.Players, player) == nil then
		table.insert(current.Players, player)
	end
	if current.Count >= settings.Presses then
		succeed(self, target, key, player, {
			Kind = "Repeat",
			Presses = current.Count,
			Players = table.clone(current.Players),
		})
		return
	end
	local fraction = current.Count / settings.Presses
	sendActivity(current, "Progressed", self.Id, target.Instance, fraction)
	self.Progressed:Fire(player, target.Instance, fraction)
	cancel(current.Timer)
	current.Timer = task.delay(settings.ResetAfter, function()
		current.Timer = nil
		if target.Activities[key] == current then
			cancelActivity(self, target, key, "Expired")
		end
	end)
end

local function timingPress(self: Interaction, target: Target, player: Player, sentAt: number?)
	local settings = self._settings
	local activity = target.Activities[player]
	local time = now()
	if activity == nil then
		local ok, reason = canStart(self, target, player)
		if not ok then
			reject(self, target, player, reason or "Denied")
			return
		end
		local started = startActivity(target, player, player)
		local round = table.clone(settings.Timing)
		round.StartAt = time
		started.Round = round
		send(player, "Timing", self.Id, target.Instance, round)
		self.Started:Fire(player, target.Instance)
		started.Timer = task.delay(round.Period * round.Sweeps, function()
			started.Timer = nil
			if target.Activities[player] == started then
				cancelActivity(self, target, player, "TimedOut")
			end
		end)
		return
	end
	local round = activity.Round
	if round == nil then
		return
	end
	-- Judge at the moment the client says it pressed, but never further back than MaxRewind.
	local at = math.clamp(sentAt or time, time - settings.MaxRewind, time)
	if at <= round.StartAt then
		return -- pressed again before the round began (a double tap)
	end
	local fine, why = canContinue(self, target, player)
	if not fine then
		cancelActivity(self, target, player, why or "Cancelled")
		return
	end
	local grade, accuracy = TimingMath.judge(round, TimingMath.position(round, at))
	if grade == "Miss" then
		cancelActivity(self, target, player, "Missed")
		return
	end
	local result: Result = { Kind = "Timing", Grade = grade :: TimingMath.Grade, Accuracy = accuracy }
	succeed(self, target, player, player, result)
end

-- An engine trigger (prompt or click), or a remote press for Remote input.
local function trigger(self: Interaction, target: Target, player: Player)
	local kind = self._settings.Kind
	if kind == "Press" then
		press(self, target, player)
	elseif kind == "Hold" then
		holdTriggered(self, target, player)
	elseif kind == "Repeat" then
		repeatPress(self, target, player)
	end
	-- Timing ignores engine triggers: InteractionClient sends them with their timestamp.
end

local function onCommand(player: Player, command: string, id: string, instance: Instance, sentAt: number?)
	local self: Interaction? = registry[id]
	if self == nil or self._destroyed then
		return
	end
	local target = self._targets[instance]
	if target == nil then
		return
	end
	local settings = self._settings
	if command == "Press" then
		if settings.Kind == "Timing" then
			timingPress(self, target, player, sentAt)
		elseif settings.Input == "Remote" then
			trigger(self, target, player)
		end
	elseif settings.Kind == "Hold" and settings.Input == "Remote" then
		if command == "Begin" then
			holdBegan(self, target, player)
		else
			holdEnded(self, target, player)
		end
	end
end

local function listen()
	if listening then
		return
	end
	listening = true
	Net.Event(EVENT_REMOTE) -- exists before any client waits for it
	Net.OnServerEvent(
		COMMAND_REMOTE,
		{ Net.OneOf({ "Press", "Begin", "End" }), Net.String(50), "Instance", "number?" },
		onCommand,
		{ RateLimit = 30, Burst = 30 }
	)
end

local function findInput(instance: Instance, className: string, name: string): Instance?
	for _, child in instance:GetChildren() do
		if child.Name == name and child:IsA(className) then
			return child
		end
	end
	return nil
end

-- Public API -------------------------------------------------------------------------------

--[=[ Creates an interaction. Attach it to targets with Attach or AttachTag. ]=]
function Interaction.new(config: Config): Interaction
	local settings = resolve(config)
	assert(
		(registry[settings.Id] :: any) == nil,
		`[NovaCoop.Interaction] an Interaction with Id "{settings.Id}" already exists`
	)
	local self = setmetatable(
		{
			Id = settings.Id,
			Kind = settings.Kind,

			Triggered = Signal.new(),
			Started = Signal.new(),
			Progressed = Signal.new(),
			Cancelled = Signal.new(),
			Rejected = Signal.new(),

			_settings = settings,
			_enabled = true,
			_targets = {},
			_disabledFor = {},
			_cooldownUntil = {},
			_tags = {},
			_connections = {},
			_destroyed = false,
		} :: Fields,
		Interaction
	)
	registry[settings.Id] = self
	listen()
	table.insert(
		self._connections,
		Players.PlayerRemoving:Connect(function(player: Player)
			for _, target in self._targets do
				if target.Activities[player] then
					cancelActivity(self, target, player, "Left")
				end
			end
			self._disabledFor[player] = nil
			self._cooldownUntil[player] = nil
		end)
	)
	return self
end

--[=[
	Makes `instance` (a BasePart, Model or Attachment) usable through this interaction.
	Prompt and Click inputs use the child named after the Id if it exists, or create one.
]=]
function Interaction.Attach(self: Interaction, instance: Instance)
	assert(typeof(instance) == "Instance", "[NovaCoop.Interaction] Attach expects an Instance")
	if self._destroyed or self._targets[instance] then
		return
	end
	local settings = self._settings
	local target: Target = {
		Instance = instance,
		Input = nil,
		Created = false,
		Enabled = true,
		Reach = REMOTE_REACH,
		Distance = 0,
		CooldownUntil = 0,
		CooldownTimer = nil,
		User = nil,
		Activities = {},
		Connections = {},
	}

	if settings.Input == "Prompt" then
		local prompt = findInput(instance, "ProximityPrompt", settings.Id) :: ProximityPrompt?
		if prompt == nil then
			local created = Instance.new("ProximityPrompt")
			created.Name = settings.Id
			created.Parent = instance
			target.Created = true
			prompt = created
		end
		local found = prompt :: ProximityPrompt
		if settings.ActionText then
			found.ActionText = settings.ActionText
		end
		if settings.ObjectText then
			found.ObjectText = settings.ObjectText
		end
		if settings.KeyCode then
			found.KeyboardKeyCode = settings.KeyCode
		end
		found.HoldDuration = if settings.Kind == "Hold" then settings.Duration else 0
		target.Input = found
		target.Reach = found.MaxActivationDistance + REACH_SLACK
		table.insert(
			target.Connections,
			found.Triggered:Connect(function(player: Player)
				trigger(self, target, player)
			end)
		)
		if settings.Kind == "Hold" then
			table.insert(
				target.Connections,
				found.PromptButtonHoldBegan:Connect(function(player: Player)
					holdBegan(self, target, player)
				end)
			)
			table.insert(
				target.Connections,
				found.PromptButtonHoldEnded:Connect(function(player: Player)
					holdEnded(self, target, player)
				end)
			)
		end
	elseif settings.Input == "Click" then
		local detector = findInput(instance, "ClickDetector", settings.Id) :: ClickDetector?
		if detector == nil then
			local created = Instance.new("ClickDetector")
			created.Name = settings.Id
			created.Parent = instance
			target.Created = true
			detector = created
		end
		local found = detector :: ClickDetector
		target.Input = found
		local distance = found:GetAttribute("NovaDistance")
		target.Distance = if type(distance) == "number" then distance else found.MaxActivationDistance
		found:SetAttribute("NovaDistance", target.Distance)
		target.Reach = target.Distance + REACH_SLACK
		table.insert(
			target.Connections,
			found.MouseClick:Connect(function(player: Player)
				trigger(self, target, player)
			end)
		)
	end
	if settings.MaxDistance then
		target.Reach = settings.MaxDistance
	end

	local input = target.Input
	if input then
		input:SetAttribute("NovaInteraction", settings.Id)
		input:SetAttribute("NovaKind", settings.Kind)
		input:AddTag(INPUT_TAG)
	end
	table.insert(
		target.Connections,
		instance.Destroying:Connect(function()
			self:Detach(instance)
		end)
	)
	self._targets[instance] = target
	refreshInput(self, target)
end

--[=[ Stops using `instance`. Interactions in progress on it are cancelled ("Left"). ]=]
function Interaction.Detach(self: Interaction, instance: Instance)
	local target = self._targets[instance]
	if target == nil then
		return
	end
	for key in table.clone(target.Activities) do
		cancelActivity(self, target, key, "Left")
	end
	self._targets[instance] = nil
	cancel(target.CooldownTimer)
	for _, connection in target.Connections do
		connection:Disconnect()
	end
	instance:SetAttribute(attributeName(self), nil)
	local input = target.Input
	if input then
		if target.Created then
			input:Destroy()
		else
			input:RemoveTag(INPUT_TAG)
			input:SetAttribute("NovaInteraction", nil)
			input:SetAttribute("NovaKind", nil)
			input:SetAttribute("NovaEnabled", nil)
			if input:IsA("ProximityPrompt") then
				input.Enabled = true
			elseif input:IsA("ClickDetector") then
				input.MaxActivationDistance = target.Distance
			end
		end
	end
end

--[=[ Attaches every instance with `tag`, including ones tagged later; untagged ones are detached. ]=]
function Interaction.AttachTag(self: Interaction, tag: string)
	if self._destroyed or self._tags[tag] then
		return
	end
	self._tags[tag] = {
		CollectionService:GetInstanceAddedSignal(tag):Connect(function(instance: Instance)
			self:Attach(instance)
		end),
		CollectionService:GetInstanceRemovedSignal(tag):Connect(function(instance: Instance)
			self:Detach(instance)
		end),
	}
	for _, instance in CollectionService:GetTagged(tag) do
		self:Attach(instance)
	end
end

--[=[ Turns the whole interaction on or off. Turning it off cancels uses in progress. ]=]
function Interaction.SetEnabled(self: Interaction, enabled: boolean)
	self._enabled = enabled
	for _, target in self._targets do
		if not enabled then
			for key in table.clone(target.Activities) do
				cancelActivity(self, target, key, "Disabled")
			end
		end
		refreshInput(self, target)
	end
end

--[=[ Turns it on or off for one player (their prompts are hidden by InteractionClient). ]=]
function Interaction.SetEnabledFor(self: Interaction, player: Player, enabled: boolean)
	if enabled then
		self._disabledFor[player] = nil
	else
		self._disabledFor[player] = true
	end
	send(player, "Enabled", self.Id, nil, enabled)
	if not enabled then
		for _, target in self._targets do
			if target.Activities[player] then
				cancelActivity(self, target, player, "Disabled")
			end
		end
	end
end

--[=[ Turns one target on or off for everyone. ]=]
function Interaction.SetTargetEnabled(self: Interaction, instance: Instance, enabled: boolean)
	local target = self._targets[instance]
	if target == nil then
		return
	end
	target.Enabled = enabled
	if not enabled then
		for key in table.clone(target.Activities) do
			cancelActivity(self, target, key, "Disabled")
		end
	end
	refreshInput(self, target)
end

--[=[ Cancels what `player` is doing (on `instance`, or on every target). ]=]
function Interaction.Cancel(self: Interaction, player: Player, instance: Instance?)
	for targetInstance, target in self._targets do
		if (instance == nil or instance == targetInstance) and target.Activities[player] then
			cancelActivity(self, target, player, "Cancelled")
		end
	end
end

--[=[ True when `player` could start using `instance` right now. ]=]
function Interaction.CanUse(self: Interaction, player: Player, instance: Instance): (boolean, string?)
	local target = self._targets[instance]
	if target == nil then
		return false, "Disabled"
	end
	return canStart(self, target, player)
end

--[=[ The player mid-interaction with `instance`, if any. ]=]
function Interaction.GetUser(self: Interaction, instance: Instance): Player?
	local target = self._targets[instance]
	return if target then target.User else nil
end

function Interaction.GetTargets(self: Interaction): { Instance }
	local list = {}
	for instance in self._targets do
		table.insert(list, instance)
	end
	return list
end

function Interaction.Destroy(self: Interaction)
	if self._destroyed then
		return
	end
	for _, connections in self._tags do
		for _, connection in connections do
			connection:Disconnect()
		end
	end
	table.clear(self._tags)
	for instance in table.clone(self._targets) do
		self:Detach(instance)
	end
	self._destroyed = true
	for _, connection in self._connections do
		connection:Disconnect()
	end
	if registry[self.Id] == self then
		registry[self.Id] = nil
	end
	for _, signal in { self.Triggered, self.Started, self.Progressed, self.Cancelled, self.Rejected } :: { any } do
		signal:Destroy()
	end
end

return Interaction
