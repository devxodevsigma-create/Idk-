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

-- Vector3 and CFrame ----------------------------------------------------------------------
-- Immutable value types with the parts of the Roblox API the toolkit and specs use.

local Vector3Meta = {}
local Vector3Methods = {}

local function vec(x, y, z)
	local v = setmetatable({ _x = x, _y = y, _z = z }, Vector3Meta)
	kinds[v] = "Vector3"
	return v
end

local function isVector(value)
	return kinds[value] == "Vector3"
end

Vector3Meta.__index = function(v, key)
	if key == "X" then
		return rawget(v, "_x")
	elseif key == "Y" then
		return rawget(v, "_y")
	elseif key == "Z" then
		return rawget(v, "_z")
	elseif key == "Magnitude" then
		return math.sqrt(v._x * v._x + v._y * v._y + v._z * v._z)
	elseif key == "Unit" then
		local m = math.sqrt(v._x * v._x + v._y * v._y + v._z * v._z)
		if m == 0 then
			return vec(0 / 0, 0 / 0, 0 / 0)
		end
		return vec(v._x / m, v._y / m, v._z / m)
	end
	local method = Vector3Methods[key]
	if method then
		return method
	end
	error(`{tostring(key)} is not a valid member of Vector3`, 2)
end
Vector3Meta.__newindex = function(_, key)
	error(`{tostring(key)} cannot be assigned to`, 2)
end
Vector3Meta.__add = function(a, b)
	return vec(a._x + b._x, a._y + b._y, a._z + b._z)
end
Vector3Meta.__sub = function(a, b)
	return vec(a._x - b._x, a._y - b._y, a._z - b._z)
end
Vector3Meta.__mul = function(a, b)
	if type(a) == "number" then
		return vec(a * b._x, a * b._y, a * b._z)
	elseif type(b) == "number" then
		return vec(a._x * b, a._y * b, a._z * b)
	end
	return vec(a._x * b._x, a._y * b._y, a._z * b._z)
end
Vector3Meta.__div = function(a, b)
	if type(b) == "number" then
		return vec(a._x / b, a._y / b, a._z / b)
	end
	return vec(a._x / b._x, a._y / b._y, a._z / b._z)
end
Vector3Meta.__unm = function(a)
	return vec(-a._x, -a._y, -a._z)
end
Vector3Meta.__eq = function(a, b)
	return a._x == b._x and a._y == b._y and a._z == b._z
end
Vector3Meta.__tostring = function(v)
	return `{v._x}, {v._y}, {v._z}`
end

function Vector3Methods.Dot(a, b)
	return a._x * b._x + a._y * b._y + a._z * b._z
end
function Vector3Methods.Cross(a, b)
	return vec(a._y * b._z - a._z * b._y, a._z * b._x - a._x * b._z, a._x * b._y - a._y * b._x)
end
function Vector3Methods.Lerp(a, b, t)
	return a + (b - a) * t
end
function Vector3Methods.Abs(a)
	return vec(math.abs(a._x), math.abs(a._y), math.abs(a._z))
end
function Vector3Methods.FuzzyEq(a, b, epsilon)
	return (a - b).Magnitude <= (epsilon or 1e-5)
end

local Vector3API = {
	new = function(x, y, z)
		return vec(x or 0, y or 0, z or 0)
	end,
}
Vector3API.zero = vec(0, 0, 0)
Vector3API.one = vec(1, 1, 1)
Vector3API.xAxis = vec(1, 0, 0)
Vector3API.yAxis = vec(0, 1, 0)
Vector3API.zAxis = vec(0, 0, 1)
H.isVector = isVector

-- CFrame: position p and row-major rotation matrix r (9 numbers).
local CFrameMeta = {}
local CFrameMethods = {}

local function cframe(px, py, pz, r)
	local cf = setmetatable({ _p = { px, py, pz }, _r = r }, CFrameMeta)
	kinds[cf] = "CFrame"
	return cf
end

local IDENTITY = { 1, 0, 0, 0, 1, 0, 0, 0, 1 }

local function matMul(a, b)
	local out = table.create(9)
	for row = 0, 2 do
		for col = 0, 2 do
			out[row * 3 + col + 1] = a[row * 3 + 1] * b[col + 1]
				+ a[row * 3 + 2] * b[3 + col + 1]
				+ a[row * 3 + 3] * b[6 + col + 1]
		end
	end
	return out
end

local function rotate(r, x, y, z)
	return r[1] * x + r[2] * y + r[3] * z, r[4] * x + r[5] * y + r[6] * z, r[7] * x + r[8] * y + r[9] * z
end

local function transpose(r)
	return { r[1], r[4], r[7], r[2], r[5], r[8], r[3], r[6], r[9] }
end

CFrameMeta.__index = function(cf, key)
	local p, r = rawget(cf, "_p"), rawget(cf, "_r")
	if key == "Position" or key == "p" then
		return vec(p[1], p[2], p[3])
	elseif key == "X" then
		return p[1]
	elseif key == "Y" then
		return p[2]
	elseif key == "Z" then
		return p[3]
	elseif key == "LookVector" then
		return vec(-r[3], -r[6], -r[9])
	elseif key == "RightVector" then
		return vec(r[1], r[4], r[7])
	elseif key == "UpVector" then
		return vec(r[2], r[5], r[8])
	elseif key == "Rotation" then
		return cframe(0, 0, 0, r)
	end
	local method = CFrameMethods[key]
	if method then
		return method
	end
	error(`{tostring(key)} is not a valid member of CFrame`, 2)
end
CFrameMeta.__newindex = function(_, key)
	error(`{tostring(key)} cannot be assigned to`, 2)
end
CFrameMeta.__mul = function(a, b)
	if isVector(b) then
		local x, y, z = rotate(a._r, b._x, b._y, b._z)
		return vec(x + a._p[1], y + a._p[2], z + a._p[3])
	end
	local x, y, z = rotate(a._r, b._p[1], b._p[2], b._p[3])
	return cframe(x + a._p[1], y + a._p[2], z + a._p[3], matMul(a._r, b._r))
end
CFrameMeta.__add = function(a, v)
	return cframe(a._p[1] + v._x, a._p[2] + v._y, a._p[3] + v._z, a._r)
end
CFrameMeta.__sub = function(a, v)
	return cframe(a._p[1] - v._x, a._p[2] - v._y, a._p[3] - v._z, a._r)
end
CFrameMeta.__eq = function(a, b)
	for i = 1, 3 do
		if a._p[i] ~= b._p[i] then
			return false
		end
	end
	for i = 1, 9 do
		if a._r[i] ~= b._r[i] then
			return false
		end
	end
	return true
end
CFrameMeta.__tostring = function(cf)
	return table.concat({ cf._p[1], cf._p[2], cf._p[3], table.unpack(cf._r) }, ", ")
end

function CFrameMethods.Inverse(cf)
	local t = transpose(cf._r)
	local x, y, z = rotate(t, -cf._p[1], -cf._p[2], -cf._p[3])
	return cframe(x, y, z, t)
end
function CFrameMethods.PointToObjectSpace(cf, v)
	return CFrameMethods.Inverse(cf) * v
end
function CFrameMethods.PointToWorldSpace(cf, v)
	return cf * v
end
function CFrameMethods.VectorToObjectSpace(cf, v)
	return vec(rotate(transpose(cf._r), v._x, v._y, v._z))
end
function CFrameMethods.VectorToWorldSpace(cf, v)
	return vec(rotate(cf._r, v._x, v._y, v._z))
end
function CFrameMethods.ToObjectSpace(cf, other)
	return CFrameMethods.Inverse(cf) * other
end
function CFrameMethods.ToWorldSpace(cf, other)
	return cf * other
end
function CFrameMethods.GetComponents(cf)
	return cf._p[1], cf._p[2], cf._p[3], table.unpack(cf._r)
end
-- Position is interpolated exactly; rotation snaps at the end (enough for the specs).
function CFrameMethods.Lerp(a, b, t)
	local p = vec(a._p[1], a._p[2], a._p[3]):Lerp(vec(b._p[1], b._p[2], b._p[3]), t)
	return cframe(p._x, p._y, p._z, if t >= 1 then b._r else a._r)
end

local function axisRotation(axis, angle)
	local c, s = math.cos(angle), math.sin(angle)
	if axis == "x" then
		return { 1, 0, 0, 0, c, -s, 0, s, c }
	elseif axis == "y" then
		return { c, 0, s, 0, 1, 0, -s, 0, c }
	end
	return { c, -s, 0, s, c, 0, 0, 0, 1 }
end

local function lookAt(at, target, up)
	up = up or vec(0, 1, 0)
	local look = (target - at).Unit
	local right = look:Cross(up).Unit
	local up2 = right:Cross(look)
	return cframe(
		at._x,
		at._y,
		at._z,
		{ right._x, up2._x, -look._x, right._y, up2._y, -look._y, right._z, up2._z, -look._z }
	)
end

local CFrameAPI = {
	new = function(...)
		local count = select("#", ...)
		local a, b = ...
		if count == 0 then
			return cframe(0, 0, 0, IDENTITY)
		elseif count == 1 then
			return cframe(a._x, a._y, a._z, IDENTITY)
		elseif count == 2 then
			return lookAt(a, b)
		elseif count == 3 then
			local x, y, z = ...
			return cframe(x, y, z, IDENTITY)
		end
		local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = ...
		return cframe(x, y, z, { r00, r01, r02, r10, r11, r12, r20, r21, r22 })
	end,
	Angles = function(rx, ry, rz)
		return cframe(0, 0, 0, matMul(matMul(axisRotation("x", rx), axisRotation("y", ry)), axisRotation("z", rz)))
	end,
	fromEulerAnglesYXZ = function(rx, ry, rz)
		return cframe(0, 0, 0, matMul(matMul(axisRotation("y", ry), axisRotation("x", rx)), axisRotation("z", rz)))
	end,
	lookAt = lookAt,
}
CFrameAPI.fromEulerAnglesXYZ = CFrameAPI.Angles
CFrameAPI.identity = cframe(0, 0, 0, IDENTITY)

local VALUE_KINDS = { Vector3 = true, CFrame = true, EnumItem = true, DateTime = true }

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

-- Fires for server listeners and for `player`'s client only (engine events such as
-- ProximityPrompt.Triggered reach the server and the client of the player who caused them).
local function fireFor(signal, player, ...)
	for _, connection in table.clone(signal._connections) do
		local ctx = connection._context
		if connection.Connected and (ctx == nil or ctx.kind ~= "client" or ctx.player == player) then
			invoke(connection, ...)
		end
	end
end

-- Fires only for listeners in contexts accepted by `accept(ctx)`.
local function fireWhere(signal, accept, ...)
	for _, connection in table.clone(signal._connections) do
		if connection.Connected and accept(connection._context) then
			invoke(connection, ...)
		end
	end
end

H.newSignal = newSignal
H.fireSignal = fireSignal
H.fireFor = fireFor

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
		computed = {},
	}
	if super then
		for _, field in
			{
				"isA",
				"propNames",
				"defaults",
				"propTypes",
				"readOnly",
				"methods",
				"events",
				"callbacks",
				"onConnect",
				"computed",
			}
		do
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
	for prop, accessors in spec.computed or {} do
		class.computed[prop] = accessors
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

local tagsMoved -- (instance, nowInGame) defined with CollectionService below

local function inGame(instance)
	local node = instance
	while node ~= nil do
		if node == game then
			return true
		end
		node = state[node].props.Parent
	end
	return false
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
	local wasInGame = game ~= nil and inGame(instance)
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
	if tagsMoved and game ~= nil then
		local nowInGame = inGame(instance)
		if nowInGame ~= wasInGame then
			tagsMoved(instance, nowInGame)
		end
	end
end

function InstanceMeta.__index(instance, key)
	local st = state[instance]
	local class = st.class
	local computed = class.computed[key]
	if computed then
		return computed.get(instance, st)
	end
	if class.propNames[key] then
		if key == "LocalPlayer" then
			local ctx = contextAt(2)
			return if ctx and ctx.kind == "client" then ctx.player else nil
		end
		local overlays = st.clientProps
		if overlays then
			local ctx = contextAt(2)
			local overlay = ctx and overlays[ctx]
			if overlay and overlay[key] ~= nil then
				return overlay[key].value
			end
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
		error(
			`{key} is a callback member of {class.name}; you can only set the callback value, get is not available`,
			2
		)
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
	local computed = class.computed[key]
	if computed then
		if computed.set == nil then
			error(`Unable to assign property {key}. Property is read only`, 2)
		end
		computed.set(instance, st, value)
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
	-- A client changing a property of an instance it did not create only changes its own copy
	-- (Roblox does not replicate it); the next server write to that property replaces it.
	local ctx = contextAt(2)
	if ctx and ctx.kind == "client" and st.owner ~= ctx then
		st.clientProps = st.clientProps or {}
		local overlay = st.clientProps[ctx] or {}
		st.clientProps[ctx] = overlay
		overlay[key] = { value = value }
		return
	end
	if st.clientProps then
		for _, overlay in st.clientProps do
			overlay[key] = nil
		end
	end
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

local tagAdded, tagRemoved = {}, {}

local function tagSignal(list, tag)
	local signal = list[tag]
	if signal == nil then
		signal = newSignal(tag)
		list[tag] = signal
	end
	return signal
end

function InstanceMethods.AddTag(self, tag)
	local st = state[self]
	st.tags = st.tags or {}
	if st.tags[tag] then
		return
	end
	st.tags[tag] = true
	if inGame(self) and tagAdded[tag] then
		fireSignal(tagAdded[tag], self)
	end
end

function InstanceMethods.RemoveTag(self, tag)
	local st = state[self]
	if not (st.tags and st.tags[tag]) then
		return
	end
	st.tags[tag] = nil
	if inGame(self) and tagRemoved[tag] then
		fireSignal(tagRemoved[tag], self)
	end
end

function InstanceMethods.HasTag(self, tag)
	local tags = state[self].tags
	return tags ~= nil and tags[tag] == true
end

function InstanceMethods.GetTags(self)
	local list = {}
	for tag in state[self].tags or {} do
		table.insert(list, tag)
	end
	return list
end

tagsMoved = function(instance, nowInGame)
	local list = { instance }
	for _, descendant in InstanceMethods.GetDescendants(instance) do
		table.insert(list, descendant)
	end
	for _, item in list do
		for tag in state[item].tags or {} do
			local signal = if nowInGame then tagAdded[tag] else tagRemoved[tag]
			if signal then
				fireSignal(signal, item)
			end
		end
	end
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
defineClass("PVInstance", "Instance", {
	methods = {
		GetPivot = function(self)
			local st = state[self]
			if st.class.isA.BasePart then
				return st.props.CFrame
			end
			local primary = st.props.PrimaryPart
			if primary then
				return state[primary].props.CFrame
			end
			if st.props.WorldPivot then
				return st.props.WorldPivot
			end
			for _, descendant in InstanceMethods.GetDescendants(self) do
				if state[descendant].class.isA.BasePart then
					return state[descendant].props.CFrame
				end
			end
			return CFrameAPI.identity
		end,
		PivotTo = function(self, target)
			local st = state[self]
			if st.class.isA.BasePart then
				self.CFrame = target
				return
			end
			local delta = target * self:GetPivot():Inverse()
			for _, descendant in InstanceMethods.GetDescendants(self) do
				if state[descendant].class.isA.BasePart then
					descendant.CFrame = delta * state[descendant].props.CFrame
				end
			end
			if st.props.PrimaryPart == nil then
				st.props.WorldPivot = target
			end
		end,
	},
})
defineClass("Model", "PVInstance", {
	creatable = true,
	props = { PrimaryPart = { type = "Instance" }, WorldPivot = {} },
})
defineClass("BasePart", "PVInstance", {
	props = {
		CFrame = { default = CFrameAPI.identity },
		Size = { default = Vector3API.new(4, 1, 2) },
		Anchored = { default = false, type = "boolean" },
		CanCollide = { default = true, type = "boolean" },
		CanTouch = { default = true, type = "boolean" },
		CanQuery = { default = true, type = "boolean" },
		Transparency = { default = 0, type = "number" },
	},
	computed = {
		Position = {
			get = function(_, st)
				return st.props.CFrame.Position
			end,
			set = function(instance, st, value)
				instance.CFrame = CFrameAPI.new(value) * st.props.CFrame.Rotation
			end,
		},
	},
})
defineClass("Part", "BasePart", { creatable = true })
defineClass("MeshPart", "BasePart", { creatable = true })
defineClass("Attachment", "Instance", {
	creatable = true,
	props = { CFrame = { default = CFrameAPI.identity } },
	computed = {
		Position = {
			get = function(_, st)
				return st.props.CFrame.Position
			end,
			set = function(instance, st, value)
				instance.CFrame = CFrameAPI.new(value) * st.props.CFrame.Rotation
			end,
		},
		WorldCFrame = {
			get = function(_, st)
				local parent = st.props.Parent
				if parent and state[parent].class.isA.BasePart then
					return state[parent].props.CFrame * st.props.CFrame
				end
				return st.props.CFrame
			end,
		},
		WorldPosition = {
			get = function(instance)
				return instance.WorldCFrame.Position
			end,
		},
	},
})
defineClass("Humanoid", "Instance", {
	creatable = true,
	props = {
		MaxHealth = { default = 100, type = "number" },
		WalkSpeed = { default = 16, type = "number" },
	},
	computed = {
		Health = {
			get = function(_, st)
				return st.health or 100
			end,
			set = function(instance, st, value)
				local maxHealth = st.props.MaxHealth
				local new = math.clamp(value, 0, maxHealth)
				st.health = new
				if st.events.HealthChanged then
					fireSignal(st.events.HealthChanged, new)
				end
				if new <= 0 and not st.dead then
					st.dead = true
					fireSignal(instance.Died)
				end
			end,
		},
		RootPart = {
			get = function(_, st)
				local parent = st.props.Parent
				return parent and findChild(parent, "HumanoidRootPart")
			end,
		},
	},
	methods = {
		TakeDamage = function(self, amount)
			self.Health = self.Health - amount
		end,
	},
	events = { "Died", "HealthChanged" },
})
defineClass("ProximityPrompt", "Instance", {
	creatable = true,
	props = {
		ActionText = { default = "Interact", type = "string" },
		ObjectText = { default = "", type = "string" },
		HoldDuration = { default = 0, type = "number" },
		MaxActivationDistance = { default = 10, type = "number" },
		RequiresLineOfSight = { default = true, type = "boolean" },
		Enabled = { default = true, type = "boolean" },
		ClickablePrompt = { default = true, type = "boolean" },
		KeyboardKeyCode = {},
		GamepadKeyCode = {},
		Style = {},
		Exclusivity = {},
		UIOffset = {},
	},
	events = {
		"Triggered",
		"TriggerEnded",
		"PromptButtonHoldBegan",
		"PromptButtonHoldEnded",
		"PromptShown",
		"PromptHidden",
	},
})
defineClass("ClickDetector", "Instance", {
	creatable = true,
	props = {
		MaxActivationDistance = { default = 32, type = "number" },
		CursorIcon = { default = "", type = "string" },
	},
	events = { "MouseClick", "RightMouseClick", "MouseHoverEnter", "MouseHoverLeave" },
})
defineClass("TeleportOptions", "Instance", {
	creatable = true,
	props = {
		ReservedServerId = { default = "", type = "string" },
		VipServerId = { default = "", type = "string" },
		ServerInstanceId = { default = "", type = "string" },
		ForcePublicServer = { default = false, type = "boolean" },
		-- deprecated by Roblox, kept so old code still runs
		ReservedServerAccessCode = { default = "", type = "string" },
		ShouldReserveServer = { default = false, type = "boolean" },
	},
	methods = {
		SetTeleportData = function(self, data)
			state[self].teleportData = H.serialize(data)
		end,
		GetTeleportData = function(self)
			return state[self].teleportData
		end,
	},
})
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
	if special == "Instance" or VALUE_KINDS[special] then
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
		GetJoinData = function(self)
			return H.serialize(state[self].joinData or {})
		end,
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
		GetPlayerFromCharacter = function(self, character)
			for _, child in state[self].children do
				if state[child].class.isA.Player and state[child].props.Character == character then
					return child
				end
			end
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

local function newTeleportConfig()
	return {
		reserveErrors = 0, -- the next N ReserveServer calls error
		asyncErrors = 0, -- the next N TeleportAsync calls error
		initFailures = {}, -- [userId] = { result = "Flooded", message = "...", count = n }
		leaveDelay = 0.5, -- seconds until a successfully teleported player leaves the server
		log = {}, -- one entry per TeleportAsync call that started a teleport
		reserved = 0,
	}
end
H.teleport = newTeleportConfig()

defineClass("TeleportService", "Instance", {
	methods = {
		ReserveServer = function(_self, placeId)
			if type(placeId) ~= "number" then
				error("Unable to cast value to std::string", 2)
			end
			task.wait(0.1)
			local config = H.teleport
			if config.reserveErrors > 0 then
				config.reserveErrors -= 1
				error("HTTP 500 (Internal Server Error)", 0)
			end
			config.reserved += 1
			return `code-{config.reserved}`, `server-{config.reserved}`
		end,
		TeleportAsync = function(self, placeId, players, options)
			if type(players) ~= "table" or #players == 0 then
				error("TeleportAsync: players must be a non-empty array of Players", 2)
			end
			task.wait(0.1)
			local config = H.teleport
			if config.asyncErrors > 0 then
				config.asyncErrors -= 1
				error("HTTP 503 (Service Unavailable)", 0)
			end
			local serverId = if options then options.ReservedServerId else ""
			table.insert(config.log, {
				placeId = placeId,
				players = table.clone(players),
				serverId = serverId,
				data = if options then options:GetTeleportData() else nil,
				time = clock.now,
			})
			for _, player in players do
				local failure = config.initFailures[player.UserId]
				if failure and (failure.count or 1) > 0 then
					failure.count = (failure.count or 1) - 1
					task.delay(0.2, function()
						fireFor(
							getEvent(self, "TeleportInitFailed"),
							player,
							player,
							H.Enum.TeleportResult[failure.result or "Failure"],
							failure.message or "Teleport failed",
							placeId,
							options
						)
					end)
				else
					task.delay(config.leaveDelay, H.removePlayer, player)
				end
			end
			return { PrivateServerId = `server-for-{serverId}`, ReservedServerAccessCode = "" }
		end,
	},
	events = { "TeleportInitFailed", "LocalPlayerArrivedFromTeleport" },
})

defineClass("ProximityPromptService", "Instance", {
	props = { Enabled = { default = true, type = "boolean" }, MaxPromptsVisible = { default = 16, type = "number" } },
	events = {
		"PromptTriggered",
		"PromptTriggerEnded",
		"PromptButtonHoldBegan",
		"PromptButtonHoldEnded",
		"PromptShown",
		"PromptHidden",
	},
})

defineClass("CollectionService", "Instance", {
	methods = {
		AddTag = function(_self, instance, tag)
			InstanceMethods.AddTag(instance, tag)
		end,
		RemoveTag = function(_self, instance, tag)
			InstanceMethods.RemoveTag(instance, tag)
		end,
		HasTag = function(_self, instance, tag)
			return InstanceMethods.HasTag(instance, tag)
		end,
		GetTags = function(_self, instance)
			return InstanceMethods.GetTags(instance)
		end,
		GetTagged = function(_self, tag)
			local list = {}
			for _, descendant in InstanceMethods.GetDescendants(game) do
				if InstanceMethods.HasTag(descendant, tag) then
					table.insert(list, descendant)
				end
			end
			return list
		end,
		GetInstanceAddedSignal = function(_self, tag)
			return tagSignal(tagAdded, tag)
		end,
		GetInstanceRemovedSignal = function(_self, tag)
			return tagSignal(tagRemoved, tag)
		end,
	},
})

defineClass("Workspace", "Model", {
	props = { CurrentCamera = { type = "Instance" } },
	methods = {
		GetServerTimeNow = function()
			return BASE_EPOCH + clock.now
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
	"TeleportService",
	"ProximityPromptService",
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
		PrivateServerId = { default = "", readOnly = true },
		PrivateServerOwnerId = { default = 0, readOnly = true },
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
		local ctx = contextAt(2)
		if ctx and ctx.kind == "client" then
			state[instance].owner = ctx
		end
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

H.Enum = Enum
H.Vector3 = Vector3API
H.CFrame = CFrameAPI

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
	env.Vector3 = Vector3API
	env.CFrame = CFrameAPI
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

-- options.joinData: what player:GetJoinData() returns (e.g. { TeleportData = ..., SourcePlaceId = ... }).
function H.addPlayer(name, userId, options)
	nextUserId += 1
	userId = userId or nextUserId
	local player = newInstance("Player")
	local st = state[player]
	st.joinData = options and options.joinData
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
	local character = state[player].props.Character
	if character then
		fireSignal(getEvent(player, "CharacterRemoving"), character)
		state[player].props.Character = nil
		InstanceMethods.Destroy(character)
	end
end

local function toVector(position)
	if position == nil then
		return Vector3API.new(0, 3, 0)
	elseif isVector(position) then
		return position
	end
	return Vector3API.new(position[1], position[2], position[3])
end
H.vec = toVector

-- Gives `player` a character (Model with HumanoidRootPart and Humanoid) at `position`
-- (a Vector3 or { x, y, z }), replacing any previous one.
function H.spawnCharacter(player, position)
	local old = state[player].props.Character
	if old then
		fireSignal(getEvent(player, "CharacterRemoving"), old)
		InstanceMethods.Destroy(old)
	end
	local character = newInstance("Model")
	character.Name = state[player].props.Name
	local root = newInstance("Part")
	root.Name = "HumanoidRootPart"
	root.Size = Vector3API.new(2, 2, 1)
	root.CFrame = CFrameAPI.new(toVector(position))
	setParent(root, character, 1)
	character.PrimaryPart = root
	local humanoid = newInstance("Humanoid")
	setParent(humanoid, character, 1)
	state[player].props.Character = character
	setParent(character, workspace, 1)
	fireSignal(getEvent(player, "CharacterAdded"), character)
	return character
end

function H.moveCharacter(player, position)
	local character = state[player].props.Character
	assert(character, "[harness] player has no character")
	character:PivotTo(CFrameAPI.new(toVector(position)))
end

function H.characterPosition(player)
	local character = state[player].props.Character
	return character and character:GetPivot().Position
end

function H.killCharacter(player)
	local character = state[player].props.Character
	assert(character, "[harness] player has no character")
	findChild(character, "Humanoid").Health = 0
end

-- A BasePart in workspace. options: { position = {x,y,z}|Vector3, size = {x,y,z}|Vector3, name, parent, cframe }
function H.part(options)
	options = options or {}
	local part = newInstance("Part")
	part.Name = options.name or "Part"
	part.Anchored = true
	if options.size then
		part.Size = toVector(options.size)
	end
	part.CFrame = options.cframe or CFrameAPI.new(toVector(options.position or { 0, 0, 0 }))
	setParent(part, options.parent or workspace, 1)
	return part
end

-- Engine events ---------------------------------------------------------------------------------
-- The engine raises these on the server and on the acting player's client. The client sees the
-- event at once; the server sees it after the network delay, like a real round trip.

local function isServerContext(ctx)
	return ctx == nil or ctx.kind ~= "client"
end

local function clientOf(player)
	return function(ctx)
		return ctx ~= nil and ctx.kind == "client" and ctx.player == player
	end
end

-- Fires `instance[eventName]` for server listeners only (no network delay).
function H.serverFire(instance, eventName, ...)
	fireWhere(getEvent(instance, eventName), isServerContext, ...)
end

-- Fires `instance[eventName]` for `player`'s client listeners only.
function H.clientFire(player, instance, eventName, ...)
	fireWhere(getEvent(instance, eventName), clientOf(player), ...)
end

local function engineEvent(player, instance, eventName, serviceEvent)
	local promptService = services.ProximityPromptService
	H.clientFire(player, instance, eventName, player)
	if serviceEvent then
		fireWhere(getEvent(promptService, serviceEvent), clientOf(player), instance, player)
	end
	task.delay(H.latency, function()
		if state[player].props.Parent ~= Players then
			return
		end
		H.serverFire(instance, eventName, player)
		if serviceEvent then
			fireWhere(getEvent(promptService, serviceEvent), isServerContext, instance, player)
		end
	end)
end

-- `player` presses a ProximityPrompt with HoldDuration 0. Returns false if it is disabled for them.
function H.triggerPrompt(player, prompt)
	if not prompt.Enabled then -- read in the server context: the real enabled state
		return false
	end
	engineEvent(player, prompt, "Triggered", "PromptTriggered")
	engineEvent(player, prompt, "TriggerEnded", "PromptTriggerEnded")
	return true
end

-- `player` holds a prompt's button for `seconds`, yielding meanwhile. It triggers only when held
-- for the full HoldDuration.
function H.holdPrompt(player, prompt, seconds)
	if not prompt.Enabled then
		return false
	end
	engineEvent(player, prompt, "PromptButtonHoldBegan", "PromptButtonHoldBegan")
	local duration = prompt.HoldDuration
	if seconds >= duration then
		task.wait(duration)
		engineEvent(player, prompt, "Triggered", "PromptTriggered")
		task.wait(seconds - duration)
		engineEvent(player, prompt, "TriggerEnded", "PromptTriggerEnded")
	else
		task.wait(seconds)
	end
	engineEvent(player, prompt, "PromptButtonHoldEnded", "PromptButtonHoldEnded")
	return true
end

-- `player` clicks a ClickDetector.
function H.click(player, detector)
	engineEvent(player, detector, "MouseClick", nil)
end

-- Sets read-only DataModel properties such as PlaceId or PrivateServerId.
function H.setGameProperty(name, value)
	state[game].props[name] = value
end

-- Restores the world between tests (Test.luau calls this before each test).
function H.resetWorld()
	H.teleport = newTeleportConfig()
	H.isStudio = true
	state[game].props.PlaceId = 0
	state[game].props.PrivateServerId = ""
	state[game].props.PrivateServerOwnerId = 0
	for _, child in InstanceMethods.GetChildren(workspace) do
		InstanceMethods.Destroy(child)
	end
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
