--!nocheck
--[[
	describe / it / expect for the specs. Each test body runs in its own thread on the
	emulated scheduler, so it can yield (H.wait, WaitForData...) and virtual time moves on
	until it finishes. A test fails when it errors, when any other thread raised an error
	that nobody caught while it ran, or when its cleanup fails.
]]

local H = ...

local realPrint = print
H.log = realPrint

local TEST_TIMEOUT = 900 -- virtual seconds
local CLEANUP_TIMEOUT = 120

local tests = {}
local stack = {}

function H.describe(name, body)
	table.insert(stack, name)
	body()
	table.remove(stack)
end

function H.it(name, body)
	local prefix = table.concat(stack, " > ")
	table.insert(tests, { name = if prefix == "" then name else `{prefix} > {name}`, body = body })
end

-- Formatting -------------------------------------------------------------------------------

local function sortKeys(a, b)
	local ta, tb = type(a), type(b)
	if ta ~= tb then
		return ta < tb
	end
	if ta == "number" or ta == "string" then
		return a < b
	end
	return tostring(a) < tostring(b)
end

local function inspect(value, depth, seen)
	depth = depth or 0
	seen = seen or {}
	local kind = H.typeof(value)
	if kind == "string" then
		return string.format("%q", value)
	elseif kind == "Instance" then
		return `Instance({value:GetFullName()})`
	elseif kind ~= "table" then
		return tostring(value)
	end
	if seen[value] then
		return "<cycle>"
	end
	if depth > 5 then
		return "{...}"
	end
	seen[value] = true
	local keys = {}
	for key in value do
		table.insert(keys, key)
	end
	table.sort(keys, sortKeys)
	local isArray = #value == #keys
	local parts = {}
	for _, key in keys do
		local shown = inspect(value[key], depth + 1, seen)
		if isArray then
			table.insert(parts, shown)
		elseif type(key) == "string" then
			table.insert(parts, `{key} = {shown}`)
		else
			table.insert(parts, `[{tostring(key)}] = {shown}`)
		end
	end
	seen[value] = nil
	return "{" .. table.concat(parts, ", ") .. "}"
end
H.inspect = inspect

local function deepEqual(a, b)
	if a == b then
		return true
	end
	if type(a) == "number" and type(b) == "number" then
		return a ~= a and b ~= b
	end
	if H.typeof(a) ~= "table" or H.typeof(b) ~= "table" then
		return false
	end
	for key, value in a do
		if not deepEqual(value, b[key]) then
			return false
		end
	end
	for key in b do
		if a[key] == nil then
			return false
		end
	end
	return true
end
H.deepEqual = deepEqual

-- expect -----------------------------------------------------------------------------------

local Matchers = {}
local Expectation = {}
Expectation.__index = function(self, key)
	if key == "never" then
		return setmetatable({ value = rawget(self, "value"), negated = not rawget(self, "negated") }, Expectation)
	end
	return Matchers[key]
end

function H.expect(value)
	return setmetatable({ value = value, negated = false }, Expectation)
end

local function check(self, pass, description)
	if self.negated then
		pass = not pass
	end
	if not pass then
		local verb = if self.negated then "not to" else "to"
		error(`expected {inspect(self.value)} {verb} {description}`, 3)
	end
end

function Matchers.toBe(self, expected)
	check(self, self.value == expected, `be {inspect(expected)}`)
end

function Matchers.toEqual(self, expected)
	check(self, deepEqual(self.value, expected), `equal {inspect(expected)}`)
end

function Matchers.toBeNil(self)
	check(self, self.value == nil, "be nil")
end

function Matchers.toBeTruthy(self)
	check(self, not not self.value, "be truthy")
end

function Matchers.toBeFalsy(self)
	check(self, not self.value, "be falsy")
end

function Matchers.toBeA(self, typeName)
	check(self, H.typeof(self.value) == typeName, `be a {typeName}`)
end

function Matchers.toBeGreaterThan(self, other)
	check(self, self.value > other, `be greater than {inspect(other)}`)
end

function Matchers.toBeLessThan(self, other)
	check(self, self.value < other, `be less than {inspect(other)}`)
end

function Matchers.toBeCloseTo(self, other, epsilon)
	epsilon = epsilon or 1e-9
	check(self, math.abs(self.value - other) <= epsilon, `be within {epsilon} of {inspect(other)}`)
end

function Matchers.toHaveLength(self, length)
	check(self, #self.value == length, `have length {length} (has {#self.value})`)
end

function Matchers.toContain(self, item)
	local found = false
	if type(self.value) == "string" then
		found = string.find(self.value, item, 1, true) ~= nil
	else
		for _, element in self.value do
			if deepEqual(element, item) then
				found = true
				break
			end
		end
	end
	check(self, found, `contain {inspect(item)}`)
end

-- expect(fn):toThrow("part of the message")
function Matchers.toThrow(self, substring)
	assert(type(self.value) == "function", "toThrow expects a function")
	local ok, err = pcall(self.value)
	local message = tostring(err)
	local pass = not ok and (substring == nil or string.find(message, substring, 1, true) ~= nil)
	if self.negated then
		pass = not pass
	end
	if not pass then
		local got = if ok then "no error" else `error: {message}`
		local verb = if self.negated then "not to" else "to"
		error(`expected function {verb} throw{if substring then ` "{substring}"` else ""}, got {got}`, 2)
	end
end

-- Running --------------------------------------------------------------------------------

local function pump(thread, timeout)
	local deadline = H._clock.now + timeout
	while coroutine.status(thread) ~= "dead" do
		if H._clock.now >= deadline then
			return false
		end
		H._stepFrame()
	end
	return true
end

local function runInThread(body, timeout)
	local result = nil
	local thread = coroutine.create(function()
		local ok, err = xpcall(body, function(message)
			return debug.traceback(tostring(message), 2)
		end)
		result = { ok = ok, err = err }
	end)
	H._resumeThread(thread)
	H._runDeferred()
	if not pump(thread, timeout) then
		pcall(coroutine.close, thread)
		return { ok = false, err = `timed out after {timeout} virtual seconds` }
	end
	return result
end

-- Registers a function to run after the current test (last registered runs first).
function H.onCleanup(callback)
	table.insert(H._cleanups, callback)
end

-- Yields the test for `seconds` of virtual time (default: one frame).
function H.wait(seconds)
	return H.task.wait(seconds)
end

local function indent(text)
	return "        " .. string.gsub(tostring(text), "\n", "\n        ")
end

function H.runAll()
	local passed, failed = 0, 0
	for _, test in tests do
		H.errors = {}
		H.warnings = {}
		H.prints = {}
		H.sent = {}
		H.kicks = {}
		H.latency = 1 / 64
		H._cleanups = {}
		H.resetWorld()

		local result = runInThread(test.body, TEST_TIMEOUT)
		local cleanup = runInThread(function()
			for i = #H._cleanups, 1, -1 do
				H._cleanups[i]()
			end
			for _, player in H.Players:GetPlayers() do
				H.removePlayer(player)
			end
			H.task.wait(1)
		end, CLEANUP_TIMEOUT)
		H.signalBehavior = H.defaultSignalBehavior

		if result.ok and cleanup.ok and #H.errors == 0 then
			passed += 1
			realPrint(`  ok    {test.name}`)
		else
			failed += 1
			realPrint(`  FAIL  {test.name}`)
			if not result.ok then
				realPrint(indent(result.err))
			end
			if not cleanup.ok then
				realPrint(indent("cleanup failed: " .. cleanup.err))
			end
			for _, err in H.errors do
				realPrint(indent("uncaught error in another thread: " .. err))
			end
			if #H.warnings > 0 then
				realPrint(indent("warnings:\n" .. table.concat(H.warnings, "\n")))
			end
		end
	end
	realPrint(`RESULT {passed} passed, {failed} failed`)
end

function H.runSpec(path, source)
	local chunk, compileError = loadstring(source, "=" .. path)
	if chunk == nil then
		realPrint(compileError)
		realPrint("RESULT 0 passed, 1 failed")
		return
	end
	setfenv(
		chunk,
		setmetatable({ H = H, describe = H.describe, it = H.it, expect = H.expect }, { __index = H.server.env })
	)
	local loaded = runInThread(chunk, 60)
	if not loaded.ok then
		realPrint("spec failed to load:\n" .. indent(loaded.err))
		realPrint("RESULT 0 passed, 1 failed")
		return
	end
	H.runAll()
end
