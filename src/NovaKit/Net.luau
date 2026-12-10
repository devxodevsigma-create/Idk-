--!strict
--[[
	Net

	Thin helpers over RemoteEvent/RemoteFunction. Remotes live in ReplicatedStorage.NovaKitNet:
	the server creates them on first use, clients wait for them.

	The part worth having is OnServerEvent / OnServerInvoke: every client call is rate limited
	per player and its arguments are checked before your handler runs. Clients are untrusted,
	so a handler only ever sees arguments that matched the checks.

	Server:
		Net.OnServerEvent("BuyUpgrade", { "string", Net.Integer(1, 100) }, function(player, id, amount)
			...
		end, { RateLimit = 5 })

	Client:
		Net.Event("BuyUpgrade"):FireServer("Speed", 1)

	Checks are strings or predicate functions:
		"string"   string, valid UTF-8, at most 256 bytes (use Net.String(n) for other limits)
		"number"   finite number (NaN and inf are rejected)
		"integer"  finite whole number
		"boolean", "Instance", "table", "any"
		add "?" to allow nil, e.g. "integer?"
	Extra arguments beyond the checks are rejected.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Signal = require(script.Parent.Packages.Signal)

export type Check = string | (value: any) -> boolean
export type Options = {
	RateLimit: number?, -- calls per second per player (default 20)
	Burst: number?, -- calls allowed back to back before limiting (default = RateLimit)
}

local FOLDER_NAME = "NovaKitNet"
local DEFAULT_RATE = 20
local DEFAULT_MAX_STRING = 256

local IS_SERVER = RunService:IsServer()
local IS_STUDIO = RunService:IsStudio()

local Net = {}

--[=[
	Fired on the server when a client call is dropped: (player, remoteName, reason).
	Useful for logging exploit attempts. Reason is "rate" or "arguments".
]=]
Net.Rejected = Signal.new() :: Signal.Signal<Player, string, string>

local function isFinite(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function validString(value: any, maxLength: number): boolean
	return type(value) == "string" and #value <= maxLength and utf8.len(value) ~= nil
end

local primitives: { [string]: (any) -> boolean } = {
	string = function(value)
		return validString(value, DEFAULT_MAX_STRING)
	end,
	number = isFinite,
	integer = function(value)
		return isFinite(value) and value % 1 == 0
	end,
	boolean = function(value)
		return type(value) == "boolean"
	end,
	Instance = function(value)
		return typeof(value) == "Instance"
	end,
	table = function(value)
		return type(value) == "table"
	end,
	any = function()
		return true
	end,
}

--[=[ String up to `maxLength` bytes, valid UTF-8. ]=]
function Net.String(maxLength: number): (any) -> boolean
	return function(value)
		return validString(value, maxLength)
	end
end

--[=[ Finite number within [min, max] (either bound optional). ]=]
function Net.Number(min: number?, max: number?): (any) -> boolean
	return function(value)
		return isFinite(value) and (min == nil or value >= min) and (max == nil or value <= max)
	end
end

--[=[ Whole number within [min, max] (either bound optional). ]=]
function Net.Integer(min: number?, max: number?): (any) -> boolean
	return function(value)
		return isFinite(value) and value % 1 == 0 and (min == nil or value >= min) and (max == nil or value <= max)
	end
end

--[=[ One of the listed values, e.g. Net.OneOf({ "Coins", "Gems" }). ]=]
function Net.OneOf(values: { any }): (any) -> boolean
	local allowed = {}
	for _, value in values do
		allowed[value] = true
	end
	return function(value)
		return value ~= nil and allowed[value] == true
	end
end

--[=[ An Instance of the given class (uses IsA, so "BasePart" accepts any part). ]=]
function Net.InstanceOf(className: string): (any) -> boolean
	return function(value)
		if typeof(value) ~= "Instance" then
			return false
		end
		local instance: Instance = value
		return instance:IsA(className)
	end
end

--[=[ Wraps a check so nil is also accepted. ]=]
function Net.Optional(check: Check): (any) -> boolean
	local predicate = Net.compileCheck(check)
	return function(value)
		return value == nil or predicate(value)
	end
end

function Net.compileCheck(check: Check): (any) -> boolean
	if type(check) == "function" then
		return check
	end
	local optional = string.sub(check, -1) == "?"
	local base = if optional then string.sub(check, 1, -2) else check
	local predicate = primitives[base]
	if not predicate then
		error(`[NovaKit.Net] unknown check "{check}"`, 3)
	end
	if optional then
		return function(value)
			return value == nil or predicate(value)
		end
	end
	return predicate
end

local function compileChecks(checks: { Check }): (...any) -> boolean
	local predicates: { (any) -> boolean } = {}
	for i, check in checks do
		predicates[i] = Net.compileCheck(check)
	end
	local count = #predicates
	return function(...)
		if select("#", ...) > count then
			return false
		end
		for i = 1, count do
			if not predicates[i]((select(i, ...))) then
				return false
			end
		end
		return true
	end
end

-- Token bucket per player. Buckets are dropped when the player leaves.
local limiters: { { [Player]: { tokens: number, last: number } } } = {}

local function newLimiter(options: Options?): (Player) -> boolean
	local rate = if options and options.RateLimit then options.RateLimit else DEFAULT_RATE
	local burst = if options and options.Burst then options.Burst else rate
	assert(rate > 0, "[NovaKit.Net] RateLimit must be positive")
	assert(burst >= 1, "[NovaKit.Net] Burst must be at least 1")

	local buckets: { [Player]: { tokens: number, last: number } } = {}
	table.insert(limiters, buckets)

	return function(player: Player): boolean
		local now = os.clock()
		local bucket = buckets[player]
		if not bucket then
			bucket = { tokens = burst, last = now }
			buckets[player] = bucket
		else
			bucket.tokens = math.min(burst, bucket.tokens + (now - bucket.last) * rate)
			bucket.last = now
		end
		if bucket.tokens < 1 then
			return false
		end
		bucket.tokens -= 1
		return true
	end
end

if IS_SERVER then
	Players.PlayerRemoving:Connect(function(player)
		for _, buckets in limiters do
			buckets[player] = nil
		end
	end)
end

local warnedRejections: { [Player]: boolean } = {}

local function reject(player: Player, name: string, reason: string)
	if IS_STUDIO and not warnedRejections[player] then
		warnedRejections[player] = true
		warn(`[NovaKit.Net] dropped {name} from {player.Name} ({reason}); further drops are not logged`)
	end
	Net.Rejected:Fire(player, name, reason)
end

local function getFolder(): Instance
	local folder = ReplicatedStorage:FindFirstChild(FOLDER_NAME)
	if folder then
		return folder
	end
	if IS_SERVER then
		local newFolder = Instance.new("Folder")
		newFolder.Name = FOLDER_NAME
		newFolder.Parent = ReplicatedStorage
		return newFolder
	end
	return ReplicatedStorage:WaitForChild(FOLDER_NAME)
end

local function getRemote(name: string, className: string): Instance
	local folder = getFolder()
	local existing = folder:FindFirstChild(name)
	if existing then
		if existing.ClassName ~= className then
			error(`[NovaKit.Net] {name} already exists as a {existing.ClassName}, not a {className}`, 3)
		end
		return existing
	end
	if IS_SERVER then
		local remote = Instance.new(className)
		remote.Name = name
		remote.Parent = folder
		return remote
	end
	return folder:WaitForChild(name)
end

--[=[
	Returns the RemoteEvent called `name` (server: creates it if needed; client: waits for it).
]=]
function Net.Event(name: string): RemoteEvent
	return getRemote(name, "RemoteEvent") :: RemoteEvent
end

--[=[
	Returns the RemoteFunction called `name` (server: creates it if needed; client: waits for it).
]=]
function Net.Function(name: string): RemoteFunction
	return getRemote(name, "RemoteFunction") :: RemoteFunction
end

--[=[
	Server only. Connects a handler that only runs for calls that pass the rate limit and
	the argument checks.
]=]
function Net.OnServerEvent(
	name: string,
	checks: { Check },
	handler: (Player, ...any) -> (),
	options: Options?
): RBXScriptConnection
	assert(IS_SERVER, "[NovaKit.Net] OnServerEvent is server only")
	local validate = compileChecks(checks)
	local allow = newLimiter(options)
	return Net.Event(name).OnServerEvent:Connect(function(player: Player, ...)
		if not allow(player) then
			reject(player, name, "rate")
		elseif not validate(...) then
			reject(player, name, "arguments")
		else
			handler(player, ...)
		end
	end)
end

--[=[
	Server only. Sets the RemoteFunction's handler with the same rate limit and checks.
	A rejected call or a handler error returns nil to the client; the error itself is only
	logged on the server so internal details are not leaked.
]=]
function Net.OnServerInvoke(name: string, checks: { Check }, handler: (Player, ...any) -> ...any, options: Options?)
	assert(IS_SERVER, "[NovaKit.Net] OnServerInvoke is server only")
	local validate = compileChecks(checks)
	local allow = newLimiter(options)
	Net.Function(name).OnServerInvoke = function(player: Player, ...)
		if not allow(player) then
			reject(player, name, "rate")
			return nil
		elseif not validate(...) then
			reject(player, name, "arguments")
			return nil
		end
		local results = table.pack(pcall(handler, player, ...))
		if not results[1] then
			warn(`[NovaKit.Net] {name} handler error: {results[2]}`)
			return nil
		end
		return table.unpack(results, 2, results.n)
	end
end

return Net
