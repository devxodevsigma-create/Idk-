--!nocheck
--[[
	A small emulation of the Roblox engine, just enough to run NovaKit (and the vendored
	ProfileStore, Signal and Trove) under the standalone `luau` CLI.

	It is not a general Roblox emulator. What it provides:
	  - a virtual clock and task scheduler (task.spawn/defer/delay/wait/cancel, Heartbeat)
	  - Instances: properties, children, events, WaitForChild, Destroy, attributes
	  - Players with PlayerAdded/PlayerRemoving/Kick
	  - RemoteEvent/RemoteFunction between a server context and any number of client
	    contexts (each with its own module cache, like separate Luau VMs), with network
	    latency, Roblox-style argument copying and queuing until a listener connects
	  - DataStoreService that answers like Studio without API access ("403"), which makes
	    ProfileStore run in its built-in offline mode; or, with H.liveDataStores, in-memory
	    DataStores so ProfileStore runs its real DataStore code (see "Live DataStores")
	  - RunService:IsServer()/IsClient() that answer per context

	Which context a call comes from is found from the calling function's environment
	(every module runs with an environment that carries its context).
]]

local H = ...

local realPrint = print
local realTypeof = typeof
local realOs = os
local realGlobals = getfenv(1)

H.verbose = H.verbose or false
H.errors = {}
H.warnings = {}
H.prints = {}
H.sent = {}
H.kicks = {}
H.latency = 1 / 64
H.defaultSignalBehavior = H.defaultSignalBehavior or "Immediate"
H.signalBehavior = H.defaultSignalBehavior
H.isStudio = true

local BASE_EPOCH = 1767225600 -- 2026-01-01T00:00:00Z
-- 64 frames per second: 1/64 is exact in binary, so virtual time never drifts.
local FRAME = 1 / 64

-- typeof ---------------------------------------------------------------------------------

local kinds = setmetatable({}, { __mode = "k" })

local function typeofShim(value)
	if type(value) == "table" then
		local kind = kinds[value]
		if kind then
			return kind
		end
	end
	return realTypeof(value)
end
H.typeof = typeofShim

-- In Roblox, Instances, signals, connections and enums are userdata, so type() says so.
local realType = type
local function typeShim(value)
	local kind = realType(value)
	if kind == "table" and kinds[value] ~= nil then
		return "userdata"
	end
	return kind
end

-- Output ---------------------------------------------------------------------------------

local function joinArgs(...)
	local count = select("#", ...)
	local parts = table.create(count)
	for i = 1, count do
		parts[i] = tostring((select(i, ...)))
	end
	return table.concat(parts, " ")
end

local function warnShim(...)
	local message = joinArgs(...)
	table.insert(H.warnings, message)
	if H.verbose then
		realPrint("  [warn] " .. message)
	end
end

local function printShim(...)
	local message = joinArgs(...)
	table.insert(H.prints, message)
	if H.verbose then
		realPrint("  [print] " .. message)
	end
end

-- Scheduler ------------------------------------------------------------------------------

local clock = { now = 0, frame = 0 }
local timers = {}
local deferredQueue = {}
local waitingOn = setmetatable({}, { __mode = "k" })
local timerSeq = 0

local function report(thread, err)
	local message = debug.traceback(thread, tostring(err))
	table.insert(H.errors, message)
	if H.verbose then
		realPrint("  [uncaught] " .. message)
	end
end

local function resumeThread(thread, ...)
	waitingOn[thread] = nil
	local ok, err = coroutine.resume(thread, ...)
	if not ok then
		report(thread, err)
	end
end

local function toThread(target, name)
	if type(target) == "function" then
		return coroutine.create(target)
	elseif type(target) == "thread" then
		return target
	end
	error(`invalid argument #1 to '{name}' (function or thread expected)`, 3)
end

local task = {}

function task.spawn(target, ...)
	local thread = toThread(target, "spawn")
	local status = coroutine.status(thread)
	if status ~= "suspended" then
		error(`cannot resume {status} coroutine`, 2)
	end
	resumeThread(thread, ...)
	return thread
end

function task.defer(target, ...)
	local thread = toThread(target, "defer")
	table.insert(deferredQueue, { thread = thread, args = table.pack(...) })
	return thread
end

local function addTimer(duration, thread, args, isWait)
	timerSeq += 1
	local timer = {
		at = clock.now + math.max(tonumber(duration) or 0, 0),
		seq = timerSeq,
		thread = thread,
		args = args,
		isWait = isWait,
		start = clock.now,
	}
	table.insert(timers, timer)
	waitingOn[thread] = timer
	return timer
end

function task.delay(duration, target, ...)
	local thread = toThread(target, "delay")
	addTimer(duration, thread, table.pack(...), false)
	return thread
end

function task.wait(duration)
	addTimer(duration, coroutine.running(), nil, true)
	return coroutine.yield()
end

function task.cancel(thread)
	if type(thread) ~= "thread" then
		error("invalid argument #1 to 'cancel' (thread expected)", 2)
	end
	local status = coroutine.status(thread)
	if status == "running" or status == "normal" then
		error("cannot cancel thread", 2)
	end
	waitingOn[thread] = nil
	for i = #timers, 1, -1 do
		if timers[i].thread == thread then
			table.remove(timers, i)
		end
	end
	for i = #deferredQueue, 1, -1 do
		if deferredQueue[i].thread == thread then
			table.remove(deferredQueue, i)
		end
	end
	if status == "suspended" then
		coroutine.close(thread)
	end
end

function task.synchronize() end
function task.desynchronize() end

local function runDeferred()
	local rounds = 0
	while #deferredQueue > 0 do
		rounds += 1
		if rounds > 10000 then
			error("the task.defer queue never drains (a defer loop?)")
		end
		local batch = deferredQueue
		deferredQueue = {}
		for _, item in batch do
			if coroutine.status(item.thread) == "suspended" then
				resumeThread(item.thread, table.unpack(item.args, 1, item.args.n))
			end
		end
	end
end

local heartbeat -- RunService.Heartbeat, set once RunService exists
local fireSignal -- defined below

local function byDue(a, b)
	if a.at ~= b.at then
		return a.at < b.at
	end
	return a.seq < b.seq
end

local function stepFrame(dt)
	dt = dt or FRAME
	clock.now += dt
	clock.frame += 1

	local due = {}
	local remaining = {}
	for _, timer in timers do
		if timer.at <= clock.now + 1e-9 then
			table.insert(due, timer)
		else
			table.insert(remaining, timer)
		end
	end
	timers = remaining
	table.sort(due, byDue)
	for _, timer in due do
		local thread = timer.thread
		if waitingOn[thread] == timer and coroutine.status(thread) == "suspended" then
			if timer.isWait then
				resumeThread(thread, clock.now - timer.start)
			else
				resumeThread(thread, table.unpack(timer.args, 1, timer.args.n))
			end
			runDeferred()
		end
	end
	runDeferred()
	if heartbeat then
		fireSignal(heartbeat, dt)
	end
	runDeferred()
end

H._clock = clock
H._stepFrame = stepFrame
H._runDeferred = runDeferred
H._resumeThread = resumeThread
H.task = task

function H.now()
	return clock.now
end

-- Real CPU time, for measuring how long something takes (os.clock is virtual in modules).
H.cpuClock = realOs.clock

-- Legacy globals, in case anything still uses them.
local function legacyWait(duration)
	local elapsed = task.wait(duration or 0.03)
	return elapsed, clock.now
end
local function legacyDelay(duration, callback)
	task.delay(duration, callback)
end
local function legacySpawn(callback)
	task.defer(callback)
end

-- Contexts -------------------------------------------------------------------------------

-- The context (server or a client) of a function on the call stack: level 1 is the function
-- calling contextAt, level 2 is its caller, and so on.
local function contextAt(level)
	local fn = debug.info(level + 1, "f")
	if fn == nil then
		return nil
	end
	local env = getfenv(fn)
	return env and env.__context
end

-- Signals --------------------------------------------------------------------------------

local SignalMethods = {}
SignalMethods.__index = SignalMethods
local ConnectionMethods = {}
ConnectionMethods.__index = ConnectionMethods

local function newSignal(name, onConnect)
	local signal = setmetatable({ _name = name, _connections = {}, _onConnect = onConnect }, SignalMethods)
	kinds[signal] = "RBXScriptSignal"
	return signal
end

local function connect(signal, fn, once, context)
	if type(fn) ~= "function" then
		error("Attempt to connect failed: Passed value is not a function", 3)
	end
	local connection = setmetatable({
		Connected = true,
		_signal = signal,
		_fn = fn,
		_once = once,
		_context = context,
	}, ConnectionMethods)
	kinds[connection] = "RBXScriptConnection"
	table.insert(signal._connections, connection)
	if signal._onConnect then
		signal._onConnect(signal, connection)
	end
	return connection
end

function SignalMethods:Connect(fn)
	return connect(self, fn, false, contextAt(2))
end

function SignalMethods:Once(fn)
	return connect(self, fn, true, contextAt(2))
end

function SignalMethods:Wait()
	local thread = coroutine.running()
	connect(self, function(...)
		task.spawn(thread, ...)
	end, true, contextAt(2))
	return coroutine.yield()
end

function ConnectionMethods:Disconnect()
	if not self.Connected then
		return
	end
	self.Connected = false
	local list = self._signal._connections
	local index = table.find(list, self)
	if index then
		table.remove(list, index)
	end
end

local function invoke(connection, ...)
	if connection._once then
		connection:Disconnect()
	end
	if H.signalBehavior == "Deferred" then
		local once = connection._once
		task.defer(function(...)
			if once or connection.Connected then
				connection._fn(...)
			end
		end, ...)
	else
		task.spawn(connection._fn, ...)
	end
end

function fireSignal(signal, ...)
	local list = signal._connections
	if #list == 0 then
		return
	end
	for _, connection in table.clone(list) do
		if connection.Connected then
			invoke(connection, ...)
		end
	end
end

H.newSignal = newSignal
H.fireSignal = fireSignal

-- Instances ------------------------------------------------------------------------------

local state = setmetatable({}, { __mode = "k" })
local classes = {}
local InstanceMeta = {}
H._state = state

local game -- the DataModel
local Players -- the Players service

local function fullName(instance)
	local names = {}
	local node = instance
	while node ~= nil and node ~= game do
		table.insert(names, 1, state[node].props.Name)
		node = state[node].props.Parent
	end
	return table.concat(names, ".")
end

local function defineClass(name, superName, spec)
	local super = superName and classes[superName]
	local class = {
		name = name,
		creatable = spec.creatable == true,
		isA = {},
		propNames = {},
		defaults = {},
		propTypes = {},
		readOnly = {},
		methods = {},
		events = {},
		callbacks = {},
		onConnect = {},
	}
	if super then
		for _, field in { "isA", "propNames", "defaults", "propTypes", "readOnly", "methods", "events", "callbacks", "onConnect" } do
			for key, value in super[field] do
				class[field][key] = value
			end
		end
	end
	class.isA[name] = true
	for prop, info in spec.props or {} do
		class.propNames[prop] = true
		class.defaults[prop] = info.default
		class.propTypes[prop] = info.type
		class.readOnly[prop] = info.readOnly == true
	end
	for methodName, fn in spec.methods or {} do
		class.methods[methodName] = fn
	end
	for _, event in spec.events or {} do
		class.events[event] = true
	end
	for _, callback in spec.callbacks or {} do
		class.callbacks[callback] = true
	end
	for event, hook in spec.onConnect or {} do
		class.onConnect[event] = hook
	end
	classes[name] = class
	return class
end

local function newInstance(className)
	local class = classes[className]
	if class == nil then
		error(`[harness] unknown class {className}`, 2)
	end
	local proxy = {}
	local st = {
		class = class,
		props = {},
		children = {},
		events = {},
		attributes = {},
		propSignals = {},
		attributeSignals = {},
	}
	for prop, default in class.defaults do
		st.props[prop] = default
	end
	st.props.Name = className
	st.props.ClassName = className
	state[proxy] = st
	kinds[proxy] = "Instance"
	return setmetatable(proxy, InstanceMeta)
end
H.newInstance = newInstance

local function getEvent(instance, name)
	local st = state[instance]
	local signal = st.events[name]
	if signal == nil then
		local hook = st.class.onConnect[name]
		signal = newSignal(name, hook and function(sig, connection)
			hook(instance, sig, connection)
		end)
		st.events[name] = signal
	end
	return signal
end

local function findChild(instance, name)
	for _, child in state[instance].children do
		if state[child].props.Name == name then
			return child
		end
	end
	return nil
end

local function setParent(instance, newParent, level)
	local st = state[instance]
	if st.parentLocked then
		error(
			`The Parent property of {st.props.Name} is locked, current parent: NULL, new parent {if newParent
				then state[newParent].props.Name
				else "NULL"}`,
			level + 1
		)
	end
	if newParent ~= nil then
		if kinds[newParent] ~= "Instance" then
			error("Unable to assign property Parent. Instance expected", level + 1)
		end
		local node = newParent
		while node ~= nil do
			if node == instance then
				error(
					`Attempt to set parent of {fullName(instance)} to {fullName(newParent)} would result in circular reference`,
					level + 1
				)
			end
			node = state[node].props.Parent
		end
	end
	local oldParent = st.props.Parent
	if oldParent == newParent then
		return
	end
	if oldParent ~= nil then
		local siblings = state[oldParent].children
		local index = table.find(siblings, instance)
		if index then
			table.remove(siblings, index)
		end
	end
	st.props.Parent = newParent
	if newParent ~= nil then
		table.insert(state[newParent].children, instance)
	end
	if oldParent ~= nil and state[oldParent].events.ChildRemoved then
		fireSignal(state[oldParent].events.ChildRemoved, instance)
	end
	if newParent ~= nil and state[newParent].events.ChildAdded then
		fireSignal(state[newParent].events.ChildAdded, instance)
	end
	if st.events.AncestryChanged then
		fireSignal(st.events.AncestryChanged, instance, newParent)
	end
	local propSignal = st.propSignals.Parent
	if propSignal then
		fireSignal(propSignal)
	end
end

function InstanceMeta.__index(instance, key)
	local st = state[instance]
	local class = st.class
	if class.propNames[key] then
		if key == "LocalPlayer" then
			local ctx = contextAt(2)
			return if ctx and ctx.kind == "client" then ctx.player else nil
		end
		return st.props[key]
	end
	local method = class.methods[key]
	if method then
		return method
	end
	if class.events[key] then
		return getEvent(instance, key)
	end
	if class.callbacks[key] then
		error(`{key} is a callback member of {class.name}; you can only set the callback value, get is not available`, 2)
	end
	local child = findChild(instance, key)
	if child then
		return child
	end
	error(`{tostring(key)} is not a valid member of {class.name} "{fullName(instance)}"`, 2)
end

local function checkPropertyType(key, expected, value)
	if expected == nil or value == nil then
		return value
	end
	local actual = typeofShim(value)
	if expected == "number" then
		if actual ~= "number" then
			error(`Unable to assign property {key}. number expected, got {actual}`, 4)
		end
	elseif expected == "string" then
		if actual == "number" then
			return tostring(value)
		elseif actual ~= "string" then
			error(`Unable to assign property {key}. string expected, got {actual}`, 4)
		end
	elseif expected == "boolean" then
		if actual ~= "boolean" then
			error(`Unable to assign property {key}. boolean expected, got {actual}`, 4)
		end
	elseif expected == "Instance" then
		if actual ~= "Instance" then
			error(`Unable to assign property {key}. Instance expected, got {actual}`, 4)
		end
	end
	return value
end

function InstanceMeta.__newindex(instance, key, value)
	local st = state[instance]
	local class = st.class
	if key == "Parent" then
		setParent(instance, value, 2)
		return
	end
	if class.callbacks[key] then
		if value ~= nil and type(value) ~= "function" then
			error(`{key} must be a function`, 2)
		end
		st.props[key] = value
		return
	end
	if not class.propNames[key] then
		error(`{tostring(key)} is not a valid member of {class.name} "{fullName(instance)}"`, 2)
	end
	if class.readOnly[key] then
		error(`Unable to assign property {key}. Property is read only`, 2)
	end
	if key == "Name" and value == nil then
		error("Unable to assign property Name. string expected, got nil", 2)
	end
	value = checkPropertyType(key, class.propTypes[key], value)
	local old = st.props[key]
	st.props[key] = value
	if old ~= value then
		local propSignal = st.propSignals[key]
		if propSignal then
			fireSignal(propSignal)
		end
		local changed = st.events.Changed
		if changed then
			if class.isA.ValueBase then
				if key == "Value" then
					fireSignal(changed, value)
				end
			else
				fireSignal(changed, key)
			end
		end
	end
end

function InstanceMeta.__tostring(instance)
	return state[instance].props.Name
end

local InstanceMethods = {}

function InstanceMethods.FindFirstChild(self, name, recursive)
	local child = findChild(self, name)
	if child or not recursive then
		return child
	end
	for _, nested in state[self].children do
		local found = InstanceMethods.FindFirstChild(nested, name, true)
		if found then
			return found
		end
	end
	return nil
end

function InstanceMethods.FindFirstChildOfClass(self, className)
	for _, child in state[self].children do
		if state[child].class.name == className then
			return child
		end
	end
	return nil
end

function InstanceMethods.FindFirstChildWhichIsA(self, className)
	for _, child in state[self].children do
		if state[child].class.isA[className] then
			return child
		end
	end
	return nil
end

function InstanceMethods.FindFirstAncestor(self, name)
	local node = state[self].props.Parent
	while node ~= nil do
		if state[node].props.Name == name then
			return node
		end
		node = state[node].props.Parent
	end
	return nil
end

function InstanceMethods.GetChildren(self)
	return table.clone(state[self].children)
end

function InstanceMethods.GetDescendants(self)
	local result = {}
	local function walk(node)
		for _, child in state[node].children do
			table.insert(result, child)
			walk(child)
		end
	end
	walk(self)
	return result
end

function InstanceMethods.IsA(self, className)
	return state[self].class.isA[className] == true
end

function InstanceMethods.IsDescendantOf(self, ancestor)
	local node = state[self].props.Parent
	while node ~= nil do
		if node == ancestor then
			return true
		end
		node = state[node].props.Parent
	end
	return false
end

function InstanceMethods.IsAncestorOf(self, descendant)
	return InstanceMethods.IsDescendantOf(descendant, self)
end

function InstanceMethods.GetFullName(self)
	return fullName(self)
end

function InstanceMethods.WaitForChild(self, name, timeout)
	local found = findChild(self, name)
	if found then
		return found
	end
	local thread = coroutine.running()
	local done = false
	local connection
	connection = connect(getEvent(self, "ChildAdded"), function(child)
		if not done and state[child].props.Name == name then
			done = true
			connection:Disconnect()
			task.spawn(thread, child)
		end
	end, false, nil)
	if timeout then
		task.delay(timeout, function()
			if not done then
				done = true
				connection:Disconnect()
				task.spawn(thread, nil)
			end
		end)
	else
		task.delay(5, function()
			if not done then
				warnShim(`Infinite yield possible on '{fullName(self)}:WaitForChild("{name}")'`)
			end
		end)
	end
	return coroutine.yield()
end

function InstanceMethods.Destroy(self)
	local st = state[self]
	if st.destroyed then
		return
	end
	st.destroyed = true
	if st.events.Destroying then
		fireSignal(st.events.Destroying)
	end
	for _, child in table.clone(st.children) do
		InstanceMethods.Destroy(child)
	end
	if st.props.Parent ~= nil then
		setParent(self, nil, 2)
	end
	st.parentLocked = true
	for _, signal in st.events do
		for _, connection in table.clone(signal._connections) do
			connection:Disconnect()
		end
	end
end

function InstanceMethods.ClearAllChildren(self)
	for _, child in table.clone(state[self].children) do
		InstanceMethods.Destroy(child)
	end
end

function InstanceMethods.GetAttribute(self, name)
	return state[self].attributes[name]
end

function InstanceMethods.SetAttribute(self, name, value)
	local st = state[self]
	local old = st.attributes[name]
	st.attributes[name] = value
	if old ~= value then
		local signal = st.attributeSignals[name]
		if signal then
			fireSignal(signal)
		end
		if st.events.AttributeChanged then
			fireSignal(st.events.AttributeChanged, name)
		end
	end
end

function InstanceMethods.GetAttributes(self)
	return table.clone(state[self].attributes)
end

function InstanceMethods.GetPropertyChangedSignal(self, property)
	local st = state[self]
	if not st.class.propNames[property] then
		error(`{property} is not a valid property name.`, 2)
	end
	local signal = st.propSignals[property]
	if signal == nil then
		signal = newSignal(property)
		st.propSignals[property] = signal
	end
	return signal
end

function InstanceMethods.GetAttributeChangedSignal(self, name)
	local st = state[self]
	local signal = st.attributeSignals[name]
	if signal == nil then
		signal = newSignal(name)
		st.attributeSignals[name] = signal
	end
	return signal
end

defineClass("Instance", nil, {
	props = {
		Name = { default = "Instance", type = "string" },
		ClassName = { readOnly = true },
		Parent = {},
		Archivable = { default = true, type = "boolean" },
	},
	methods = InstanceMethods,
	events = {
		"ChildAdded",
		"ChildRemoved",
		"AncestryChanged",
		"Destroying",
		"Changed",
		"AttributeChanged",
	},
})

-- Plain containers and values ---------------------------------------------------------------

defineClass("Folder", "Instance", { creatable = true })
defineClass("Configuration", "Instance", { creatable = true })
defineClass("PVInstance", "Instance", {})
defineClass("Model", "PVInstance", { creatable = true })
defineClass("BasePart", "PVInstance", {})
defineClass("Part", "BasePart", { creatable = true })
defineClass("LuaSourceContainer", "Instance", {})
defineClass("ModuleScript", "LuaSourceContainer", {})
defineClass("BaseScript", "LuaSourceContainer", { props = { Enabled = { default = true, type = "boolean" } } })
defineClass("Script", "BaseScript", {})
defineClass("LocalScript", "Script", {})
defineClass("ValueBase", "Instance", {})
defineClass("NumberValue", "ValueBase", { creatable = true, props = { Value = { default = 0, type = "number" } } })
defineClass("IntValue", "ValueBase", { creatable = true, props = { Value = { default = 0, type = "number" } } })
defineClass("StringValue", "ValueBase", { creatable = true, props = { Value = { default = "", type = "string" } } })
defineClass("BoolValue", "ValueBase", { creatable = true, props = { Value = { default = false, type = "boolean" } } })
defineClass("ObjectValue", "ValueBase", { creatable = true, props = { Value = { type = "Instance" } } })
defineClass("DataStoreOptions", "Instance", {
	creatable = true,
	methods = {
		SetExperimentalFeatures = function(self, features)
			state[self].experimentalFeatures = features
		end,
	},
})

-- Networking -----------------------------------------------------------------------------

-- Copies a value the way Roblox does when it crosses the network: tables are rebuilt (no
-- metatables, not frozen), a table with [1] is an array (only 1..n is kept), otherwise only
-- string keys survive and number keys become strings. Instances are passed by reference.
local function serialize(value, seen)
	local kind = type(value)
	if kind == "function" or kind == "thread" then
		error(`[harness] cannot send a {kind} through a remote`, 0)
	end
	if kind ~= "table" then
		return value
	end
	local special = kinds[value]
	if special == "Instance" then
		return value
	elseif special ~= nil then
		error(`[harness] cannot send {special} through a remote`, 0)
	end
	if seen[value] then
		error("[harness] cannot send a table that contains itself", 0)
	end
	seen[value] = true
	local copy = {}
	if rawget(value, 1) ~= nil then
		local i = 1
		while rawget(value, i) ~= nil do
			copy[i] = serialize(rawget(value, i), seen)
			i += 1
		end
	else
		for key, child in next, value do
			local keyKind = type(key)
			if keyKind == "string" then
				copy[key] = serialize(child, seen)
			elseif keyKind == "number" then
				copy[tostring(key)] = serialize(child, seen)
			end
		end
	end
	seen[value] = nil
	return copy
end
H.serialize = function(value)
	return serialize(value, {})
end

local function pack(...)
	local count = select("#", ...)
	local args = table.create(count)
	for i = 1, count do
		args[i] = serialize((select(i, ...)), {})
	end
	return { n = count, args = args }
end

local function unpackCopy(packet)
	local copy = table.create(packet.n)
	for i = 1, packet.n do
		copy[i] = serialize(packet.args[i], {})
	end
	return copy, packet.n
end

local serverQueues = setmetatable({}, { __mode = "k" }) -- remote -> { {player, packet} }
local clientQueues = setmetatable({}, { __mode = "k" }) -- remote -> { {player, packet} }

local function deliverToServer(remote, player, packet)
	if state[player].props.Parent ~= Players then
		return -- the sender left; Roblox drops it
	end
	local signal = getEvent(remote, "OnServerEvent")
	if #signal._connections == 0 then
		local queue = serverQueues[remote] or {}
		serverQueues[remote] = queue
		table.insert(queue, { player = player, packet = packet })
		return
	end
	local args, count = unpackCopy(packet)
	fireSignal(signal, player, table.unpack(args, 1, count))
end

local function deliverToClient(remote, player, packet)
	if state[player].props.Parent ~= Players then
		return
	end
	local signal = getEvent(remote, "OnClientEvent")
	local delivered = false
	for _, connection in table.clone(signal._connections) do
		local ctx = connection._context
		if connection.Connected and ctx and ctx.kind == "client" and ctx.player == player then
			delivered = true
			local args, count = unpackCopy(packet)
			invoke(connection, table.unpack(args, 1, count))
		end
	end
	if not delivered then
		local queue = clientQueues[remote] or {}
		clientQueues[remote] = queue
		table.insert(queue, { player = player, packet = packet })
	end
end

local function sendToServer(remote, player, packet)
	task.delay(H.latency, deliverToServer, remote, player, packet)
end

local function sendToClient(remote, player, packet)
	task.delay(H.latency, deliverToClient, remote, player, packet)
end

local function flushServerQueue(remote)
	local queue = serverQueues[remote]
	if queue == nil then
		return
	end
	serverQueues[remote] = nil
	for _, item in queue do
		task.defer(deliverToServer, remote, item.player, item.packet)
	end
end

local function flushClientQueue(remote, _signal, connection)
	local queue = clientQueues[remote]
	local ctx = connection._context
	if queue == nil or ctx == nil or ctx.kind ~= "client" then
		return
	end
	local keep = {}
	for _, item in queue do
		if item.player == ctx.player then
			task.defer(deliverToClient, remote, item.player, item.packet)
		else
			table.insert(keep, item)
		end
	end
	clientQueues[remote] = if #keep > 0 then keep else nil
end

local function isPlayer(value)
	return kinds[value] == "Instance" and state[value].class.isA.Player == true
end

local function logSent(remote, player, packet)
	local args = unpackCopy(packet)
	table.insert(H.sent, {
		remote = remote,
		name = state[remote].props.Name,
		player = player,
		args = args,
		n = packet.n,
		time = clock.now,
	})
end

defineClass("BaseRemoteEvent", "Instance", {})
local remoteEventSpec = {
	creatable = true,
	methods = {
		FireServer = function(self, ...)
			local ctx = contextAt(2)
			if ctx == nil or ctx.kind ~= "client" then
				error("FireServer can only be called from the client", 2)
			end
			sendToServer(self, ctx.player, pack(...))
		end,
		FireClient = function(self, player, ...)
			local ctx = contextAt(2)
			if ctx and ctx.kind == "client" then
				error("FireClient can only be called from the server", 2)
			end
			if not isPlayer(player) then
				error("FireClient: player argument must be a Player object", 2)
			end
			local packet = pack(...)
			logSent(self, player, packet)
			sendToClient(self, player, packet)
		end,
		FireAllClients = function(self, ...)
			local ctx = contextAt(2)
			if ctx and ctx.kind == "client" then
				error("FireAllClients can only be called from the server", 2)
			end
			local packet = pack(...)
			for _, player in Players:GetPlayers() do
				logSent(self, player, packet)
				sendToClient(self, player, packet)
			end
		end,
	},
	events = { "OnServerEvent", "OnClientEvent" },
	onConnect = {
		OnServerEvent = function(remote)
			flushServerQueue(remote)
		end,
		OnClientEvent = function(remote, signal, connection)
			flushClientQueue(remote, signal, connection)
		end,
	},
}
defineClass("RemoteEvent", "BaseRemoteEvent", remoteEventSpec)
defineClass("UnreliableRemoteEvent", "BaseRemoteEvent", remoteEventSpec)

local function invokeServerAs(remote, player, ...)
	local packet = pack(...)
	task.wait(H.latency)
	local st = state[remote]
	local waited = 0
	while st.props.OnServerInvoke == nil do
		waited += task.wait()
		if waited > 30 then
			error("[harness] OnServerInvoke was never set", 2)
		end
	end
	local args, count = unpackCopy(packet)
	local results = table.pack(pcall(st.props.OnServerInvoke, player, table.unpack(args, 1, count)))
	task.wait(H.latency)
	if not results[1] then
		error(results[2], 2)
	end
	local out = table.create(results.n - 1)
	for i = 2, results.n do
		out[i - 1] = serialize(results[i], {})
	end
	return table.unpack(out, 1, results.n - 1)
end

defineClass("RemoteFunction", "Instance", {
	creatable = true,
	callbacks = { "OnServerInvoke", "OnClientInvoke" },
	methods = {
		InvokeServer = function(self, ...)
			local ctx = contextAt(2)
			if ctx == nil or ctx.kind ~= "client" then
				error("InvokeServer can only be called from the client", 2)
			end
			return invokeServerAs(self, ctx.player, ...)
		end,
		InvokeClient = function()
			error("[harness] InvokeClient is not emulated", 2)
		end,
	},
})

-- Players ----------------------------------------------------------------------------------

defineClass("Player", "Instance", {
	props = {
		UserId = { default = 0, type = "number", readOnly = true },
		DisplayName = { default = "", type = "string" },
		AccountAge = { default = 0, type = "number" },
		Character = { type = "Instance" },
	},
	methods = {
		Kick = function(self, message)
			local st = state[self]
			if st.kickMessage ~= nil then
				return
			end
			st.kickMessage = if message == nil then "" else tostring(message)
			table.insert(H.kicks, { player = self, message = st.kickMessage })
			task.defer(function()
				if state[self].props.Parent == Players then
					H.removePlayer(self)
				end
			end)
		end,
	},
	events = { "CharacterAdded", "CharacterRemoving" },
})

defineClass("Players", "Instance", {
	props = {
		LocalPlayer = { readOnly = true },
		MaxPlayers = { default = 50, type = "number" },
	},
	methods = {
		GetPlayers = function(self)
			local list = {}
			for _, child in state[self].children do
				if state[child].class.isA.Player then
					table.insert(list, child)
				end
			end
			return list
		end,
		GetPlayerByUserId = function(self, userId)
			for _, child in state[self].children do
				if state[child].class.isA.Player and state[child].props.UserId == userId then
					return child
				end
			end
			return nil
		end,
		GetPlayerFromCharacter = function()
			return nil
		end,
	},
	events = { "PlayerAdded", "PlayerRemoving" },
})

-- Services ---------------------------------------------------------------------------------

defineClass("RunService", "Instance", {
	methods = {
		IsServer = function()
			local ctx = contextAt(2)
			return not (ctx and ctx.kind == "client")
		end,
		IsClient = function()
			local ctx = contextAt(2)
			return ctx ~= nil and ctx.kind == "client"
		end,
		IsStudio = function()
			return H.isStudio
		end,
		IsRunning = function()
			return true
		end,
		IsRunMode = function()
			return false
		end,
		IsEdit = function()
			return false
		end,
	},
	events = { "Heartbeat", "Stepped", "RenderStepped", "PreSimulation", "PostSimulation", "PreRender" },
})

local function apiDenied()
	-- What Studio reports when "Enable Studio Access to API Services" is off.
	error("502: API Services rejected request with error. HTTP 403 (Forbidden)", 0)
end

local dataStoreMethods = {
	SetAsync = apiDenied,
	GetAsync = apiDenied,
	UpdateAsync = apiDenied,
	RemoveAsync = apiDenied,
	IncrementAsync = apiDenied,
	ListVersionsAsync = apiDenied,
	GetVersionAsync = apiDenied,
}

-- Live DataStores ------------------------------------------------------------------------
-- Opt in by setting H.liveDataStores = true (usually with H.isStudio = false, like a live
-- server) before ProfileStore is first required. Values are kept in memory per store and key
-- and copied the way a DataStore stores JSON, so nothing shares tables with the game, and
-- every request takes H.dataStoreLatency seconds. ProfileStore then runs its real DataStore
-- code (session locks in the saved metadata, final saves, BindToClose) instead of its mock.
H.liveDataStores = false
H.dataStoreLatency = 0.05
local liveData = {} -- [store name] = { [key] = entry }

-- Copies `value` like storing it as JSON would, and errors where a DataStore would refuse it.
local function storeCopy(value, path, seen)
	local kind = typeShim(value)
	if kind == "nil" or kind == "boolean" then
		return value
	elseif kind == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			error(`[harness DataStore] can't store {value} at {path}`, 0)
		end
		return value
	elseif kind == "string" then
		if utf8.len(value) == nil then
			error(`[harness DataStore] can't store a string that is not valid UTF-8 at {path}`, 0)
		end
		return value
	elseif kind == "buffer" then
		local copy = buffer.create(buffer.len(value))
		buffer.copy(copy, 0, value)
		return copy
	elseif kind == "table" then
		if seen[value] then
			error(`[harness DataStore] can't store a table that contains itself at {path}`, 0)
		end
		seen[value] = true
		local copy = {}
		local length = #value
		local hasStringKey = false
		for key, child in value do
			if type(key) == "string" then
				hasStringKey = true
			elseif type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > length then
				error(`[harness DataStore] can't store a table with key {tostring(key)} at {path}`, 0)
			end
			copy[key] = storeCopy(child, `{path}.{tostring(key)}`, seen)
		end
		if hasStringKey and length > 0 then
			error(`[harness DataStore] can't store a table with both array and string keys at {path}`, 0)
		end
		seen[value] = nil
		return copy
	end
	error(`[harness DataStore] can't store a {kind} at {path}`, 0)
end

local function newKeyInfo(entry)
	local info = {
		Version = tostring(entry.version),
		CreatedTime = entry.created,
		UpdatedTime = entry.updated,
		GetUserIds = function(_self)
			return table.clone(entry.userIds)
		end,
		GetMetadata = function(_self)
			return storeCopy(entry.metadata, "metadata", {})
		end,
	}
	kinds[info] = "Instance"
	return info
end

local function writeEntry(storeName, key, value, userIds, metadata)
	local store = liveData[storeName] or {}
	liveData[storeName] = store
	local now = math.floor((BASE_EPOCH + clock.now) * 1000)
	local copied = storeCopy(value, `{storeName}/{key}`, {})
	local copiedMetadata = if type(metadata) == "table" then storeCopy(metadata, "metadata", {}) else {}
	local entry = store[key] or { version = 0, created = now }
	entry.version += 1
	entry.updated = now
	entry.value = copied
	entry.userIds = if type(userIds) == "table" then table.clone(userIds) else {}
	entry.metadata = copiedMetadata
	store[key] = entry
	return entry
end

local liveDataStoreMethods = {}

function liveDataStoreMethods.GetAsync(self, key)
	task.wait(H.dataStoreLatency)
	local entry = liveData[self.Name] and liveData[self.Name][key]
	if entry == nil then
		return nil, nil
	end
	return storeCopy(entry.value, key, {}), newKeyInfo(entry)
end

function liveDataStoreMethods.SetAsync(self, key, value, userIds)
	task.wait(H.dataStoreLatency)
	return tostring(writeEntry(self.Name, key, value, userIds, nil).version)
end

function liveDataStoreMethods.UpdateAsync(self, key, transform)
	task.wait(H.dataStoreLatency)
	local entry = liveData[self.Name] and liveData[self.Name][key]
	local current = if entry then storeCopy(entry.value, key, {}) else nil
	local new, userIds, metadata = transform(current, if entry then newKeyInfo(entry) else nil)
	if new == nil then
		return nil, nil -- the transform cancelled the update
	end
	entry = writeEntry(self.Name, key, new, userIds, metadata)
	return storeCopy(entry.value, key, {}), newKeyInfo(entry)
end

function liveDataStoreMethods.RemoveAsync(self, key)
	task.wait(H.dataStoreLatency)
	local store = liveData[self.Name]
	local entry = store and store[key]
	if entry == nil then
		return nil, nil
	end
	store[key] = nil
	return storeCopy(entry.value, key, {}), newKeyInfo(entry)
end

-- The value saved under `key` in a live DataStore (a copy), or nil.
function H.dataStoreValue(storeName, key)
	local entry = liveData[storeName] and liveData[storeName][key]
	return if entry then storeCopy(entry.value, key, {}) else nil
end

-- The user ids saved with `key` in a live DataStore (what DataStoreKeyInfo:GetUserIds returns).
function H.dataStoreUserIds(storeName, key)
	local entry = liveData[storeName] and liveData[storeName][key]
	return if entry then table.clone(entry.userIds) else nil
end

local function newDataStore(name)
	return setmetatable({ Name = name }, {
		__index = if H.liveDataStores then liveDataStoreMethods else dataStoreMethods,
	})
end

defineClass("DataStoreService", "Instance", {
	methods = {
		GetDataStore = function(_self, name)
			return newDataStore(name)
		end,
		GetOrderedDataStore = function(_self, name)
			return newDataStore(name)
		end,
		GetRequestBudgetForRequestType = function()
			return 100
		end,
	},
})

local subscriptions = {}
defineClass("MessagingService", "Instance", {
	methods = {
		SubscribeAsync = function(_self, topic, callback)
			local list = subscriptions[topic] or {}
			subscriptions[topic] = list
			local entry = { callback = callback }
			table.insert(list, entry)
			local connection = setmetatable({ Connected = true }, {
				__index = {
					Disconnect = function(this)
						this.Connected = false
						local index = table.find(list, entry)
						if index then
							table.remove(list, index)
						end
					end,
				},
			})
			kinds[connection] = "RBXScriptConnection"
			return connection
		end,
		PublishAsync = function(_self, topic, message)
			for _, entry in table.clone(subscriptions[topic] or {}) do
				task.spawn(entry.callback, { Data = message, Sent = BASE_EPOCH + clock.now })
			end
		end,
	},
})

local guidCounter = 0
defineClass("HttpService", "Instance", {
	methods = {
		GenerateGUID = function(_self, wrap)
			guidCounter += 1
			local guid = string.format("%08X-0000-4000-8000-%012X", guidCounter, guidCounter)
			if wrap == nil or wrap == true then
				guid = "{" .. guid .. "}"
			end
			return guid
		end,
	},
})

local closeCallbacks = {}
local services = {}

local SERVICE_NAMES = {
	"Workspace",
	"Players",
	"ReplicatedStorage",
	"ReplicatedFirst",
	"ServerScriptService",
	"ServerStorage",
	"StarterPlayer",
	"StarterGui",
	"StarterPack",
	"Lighting",
	"SoundService",
	"CollectionService",
	"TweenService",
	"RunService",
	"DataStoreService",
	"MessagingService",
	"HttpService",
}

for _, name in SERVICE_NAMES do
	if classes[name] == nil then
		defineClass(name, "Instance", {})
	end
end

local function getService(name)
	local service = services[name]
	if service then
		return service
	end
	if table.find(SERVICE_NAMES, name) == nil then
		error(`'{tostring(name)}' is not a valid Service name`, 3)
	end
	service = newInstance(name)
	service.Name = name
	services[name] = service
	setParent(service, game, 1)
	return service
end

defineClass("DataModel", "Instance", {
	props = {
		PlaceId = { default = 0, readOnly = true },
		GameId = { default = 0, readOnly = true },
		JobId = { default = "", readOnly = true },
		PlaceVersion = { default = 0, readOnly = true },
		CreatorId = { default = 0, readOnly = true },
	},
	methods = {
		GetService = function(_self, name)
			return getService(name)
		end,
		FindService = function(_self, name)
			return services[name]
		end,
		BindToClose = function(_self, callback)
			table.insert(closeCallbacks, callback)
		end,
		IsLoaded = function()
			return true
		end,
	},
	events = { "Close", "Loaded" },
})

game = newInstance("DataModel")
game.Name = "Game"
for _, name in SERVICE_NAMES do
	getService(name)
end
Players = services.Players
heartbeat = getEvent(services.RunService, "Heartbeat")
local workspace = services.Workspace

H.game = game
H.Players = Players
H.services = services

-- Globals: Instance, Enum, DateTime, os ---------------------------------------------------------

local InstanceAPI = {
	new = function(className, parent)
		local class = classes[className]
		if class == nil or not class.creatable then
			error(`Unable to create an Instance of type "{tostring(className)}"`, 2)
		end
		local instance = newInstance(className)
		if parent ~= nil then
			setParent(instance, parent, 2)
		end
		return instance
	end,
}

local Enum = setmetatable({}, {
	__index = function(enums, enumName)
		local enumType = setmetatable({}, {
			__index = function(items, itemName)
				local item = { Name = itemName, EnumType = items, Value = 0 }
				kinds[item] = "EnumItem"
				rawset(items, itemName, item)
				return item
			end,
		})
		kinds[enumType] = "Enum"
		rawset(enums, enumName, enumType)
		return enumType
	end,
})

local function newDateTime(seconds)
	local value = { UnixTimestamp = math.floor(seconds), UnixTimestampMillis = math.floor(seconds * 1000) }
	kinds[value] = "DateTime"
	return value
end

local DateTimeShim = {
	now = function()
		return newDateTime(BASE_EPOCH + clock.now)
	end,
	fromUnixTimestamp = function(seconds)
		return newDateTime(seconds)
	end,
	fromUnixTimestampMillis = function(millis)
		return newDateTime(millis / 1000)
	end,
}

local osShim = setmetatable({
	clock = function()
		return clock.now
	end,
	time = function(t)
		if t ~= nil then
			return realOs.time(t)
		end
		return BASE_EPOCH + math.floor(clock.now)
	end,
}, { __index = realOs })

local function tickShim()
	return BASE_EPOCH + clock.now
end

local function timeShim()
	return clock.now
end

-- Contexts and require ---------------------------------------------------------------------

local sharedTable = {}

local function loadChunk(st)
	local source = st.source
	if source == nil then
		error(`[harness] {fullName(st.instance)} has no source`, 3)
	end
	local chunk, compileError = loadstring(source.code, "=" .. source.path)
	if chunk == nil then
		error(compileError, 0)
	end
	return chunk
end

local function requireModule(ctx, target)
	if kinds[target] ~= "Instance" or not state[target].class.isA.ModuleScript then
		error("Attempted to call require with invalid argument(s).", 3)
	end
	local cached = ctx.cache[target]
	if cached then
		if cached.ok then
			return cached.value
		end
		error("Requested module experienced an error while loading", 3)
	end
	if ctx.loading[target] then
		error(`Requested module was required recursively ({fullName(target)})`, 3)
	end
	local st = state[target]
	st.instance = target
	local chunk = loadChunk(st)
	setfenv(chunk, setmetatable({ script = target }, { __index = ctx.env }))
	ctx.loading[target] = true
	local results = table.pack(pcall(chunk))
	ctx.loading[target] = nil
	if not results[1] then
		ctx.cache[target] = { ok = false }
		error(results[2], 0)
	end
	if results.n ~= 2 then
		ctx.cache[target] = { ok = false }
		error(`Module code did not return exactly one value ({fullName(target)})`, 3)
	end
	ctx.cache[target] = { ok = true, value = results[2] }
	return results[2]
end

local contexts = {}

local function newContext(kind, player)
	local ctx = { kind = kind, player = player, cache = {}, loading = {} }
	local env = setmetatable({}, { __index = realGlobals })
	env.__context = ctx
	env.game = game
	env.Game = game
	env.workspace = workspace
	env.Workspace = workspace
	env.task = task
	env.typeof = typeofShim
	env.type = typeShim
	env.Instance = InstanceAPI
	env.Enum = Enum
	env.DateTime = DateTimeShim
	env.warn = warnShim
	env.print = printShim
	env.os = osShim
	env.tick = tickShim
	env.time = timeShim
	env.wait = legacyWait
	env.delay = legacyDelay
	env.spawn = legacySpawn
	env.shared = sharedTable
	env.require = function(target)
		return requireModule(ctx, target)
	end
	ctx.env = env

	function ctx.require(target)
		if type(target) == "string" then
			target = H.find(target)
		end
		return requireModule(ctx, target)
	end

	-- Runs a Script/LocalScript's source in this context, in its own thread.
	function ctx.run(scriptInstance)
		local st = state[scriptInstance]
		st.instance = scriptInstance
		local chunk = loadChunk(st)
		setfenv(chunk, setmetatable({ script = scriptInstance }, { __index = env }))
		return task.spawn(chunk)
	end

	table.insert(contexts, ctx)
	return ctx
end

H.server = newContext("server", nil)

-- A client "VM" for `player`: its own module cache, RunService:IsClient() is true, remotes
-- fired to `player` reach it.
function H.client(player)
	assert(isPlayer(player), "[harness] H.client expects a Player")
	return newContext("client", player)
end

-- Instance helpers ---------------------------------------------------------------------------

-- Finds an instance from a dotted path starting at a service: "ReplicatedStorage.NovaKit.Net".
function H.find(path)
	local node = game
	for _, name in string.split(path, ".") do
		local child = findChild(node, name)
		if child == nil then
			error(`[harness] {path}: no {name} in {fullName(node)}`, 2)
		end
		node = child
	end
	return node
end

local function ensureFolder(parent, name)
	local existing = findChild(parent, name)
	if existing then
		return existing
	end
	if parent == game then
		return getService(name)
	end
	local folder = newInstance("Folder")
	folder.Name = name
	setParent(folder, parent, 1)
	return folder
end

-- Builds the tree from the bundler's list: { instancePath, className, filePath, source }.
function H.boot(files)
	for _, file in files do
		local names = string.split(file[1], "/")
		local parent = game
		for i = 1, #names - 1 do
			parent = ensureFolder(parent, names[i])
		end
		local name = names[#names]
		if file[2] == "Folder" then
			ensureFolder(parent, name)
		else
			if findChild(parent, name) then
				error(`[harness] duplicate instance {file[1]}`)
			end
			local instance = newInstance(file[2])
			instance.Name = name
			state[instance].source = { path = file[3], code = file[4] }
			setParent(instance, parent, 1)
		end
	end
end

-- Creates a ModuleScript with `source` (tests only; Roblox scripts can't do this).
function H.createModule(parent, name, source)
	local module = newInstance("ModuleScript")
	module.Name = name
	state[module].source = { path = `{fullName(parent)}.{name}`, code = source }
	setParent(module, parent, 1)
	return module
end

-- Players helpers ----------------------------------------------------------------------------

local nextUserId = 1000

function H.addPlayer(name, userId)
	nextUserId += 1
	userId = userId or nextUserId
	local player = newInstance("Player")
	local st = state[player]
	st.props.Name = name or `Player{userId}`
	st.props.DisplayName = st.props.Name
	st.props.UserId = userId
	setParent(player, Players, 1)
	fireSignal(getEvent(Players, "PlayerAdded"), player)
	return player
end

function H.removePlayer(player)
	if state[player].props.Parent ~= Players then
		return
	end
	fireSignal(getEvent(Players, "PlayerRemoving"), player)
	setParent(player, nil, 1)
end

function H.kickMessage(player)
	return state[player].kickMessage
end

-- Simulates `player`'s client (possibly an exploiter) firing a remote with any arguments.
function H.fireServer(player, remote, ...)
	sendToServer(remote, player, pack(...))
end

-- Simulates `player`'s client invoking a RemoteFunction; yields like InvokeServer.
function H.invokeServer(player, remote, ...)
	return invokeServerAs(remote, player, ...)
end

-- Runs game:BindToClose callbacks (each in its own thread) and waits up to 30s for them.
function H.closeGame()
	local running = 0
	for _, callback in closeCallbacks do
		running += 1
		task.spawn(function()
			callback()
			running -= 1
		end)
	end
	local waited = 0
	while running > 0 and waited < 30 do
		waited += task.wait()
	end
end

-- Captured output -------------------------------------------------------------------------

function H.takeWarnings()
	local list = H.warnings
	H.warnings = {}
	return list
end

function H.takeErrors()
	local list = H.errors
	H.errors = {}
	return list
end

function H.takeSent()
	local list = H.sent
	H.sent = {}
	return list
end

-- True if any captured warning contains `text`.
function H.warned(text)
	for _, message in H.warnings do
		if string.find(message, text, 1, true) then
			return true
		end
	end
	return false
end
