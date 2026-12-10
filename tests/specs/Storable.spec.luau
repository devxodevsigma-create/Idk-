--!nocheck
local Storable = require(game:GetService("ReplicatedStorage").NovaKit.Storable)

local function problem(value)
	local ok, message = Storable.check(value)
	expect(ok):toBe(false)
	return message
end

describe("Storable.check", function()
	it("accepts what DataStores can save", function()
		local values = {
			0,
			-5.5,
			1e308,
			"text",
			"日本語",
			true,
			false,
			{},
			{ 1, 2, 3 },
			{ a = 1, b = { c = { 1, 2 } } },
			{ { x = 1 }, { x = 2 } },
			buffer.create(4),
		}
		for _, value in values do
			local ok, message = Storable.check(value)
			if not ok then
				error(`rejected {H.inspect(value)}: {message}`)
			end
		end
		expect((Storable.check(nil))):toBe(true)
	end)

	it("allows the same table twice when it is not a cycle", function()
		local shared = { 1, 2 }
		expect((Storable.check({ a = shared, b = shared }))):toBe(true)
	end)

	it("rejects NaN and infinity and says where", function()
		expect(problem({ a = { b = 0 / 0 } })):toContain("a.b is NaN")
		expect(problem({ 1, math.huge })):toContain("[2] is infinite")
		expect(problem(-math.huge)):toContain("value is infinite")
	end)

	it("rejects strings and keys that are not valid UTF-8", function()
		expect(problem("\255")):toContain("not valid UTF-8")
		expect(problem({ ["\255"] = 1 })):toContain("key that is not valid UTF-8")
	end)

	it("rejects functions, threads, Instances and userdata", function()
		expect(problem(function() end)):toContain("unsupported type function")
		expect(problem(coroutine.create(function() end))):toContain("unsupported type thread")
		expect(problem({ Part = Instance.new("Part") })):toContain("Part has unsupported type Instance")
		expect(problem(newproxy())):toContain("unsupported type userdata")
	end)

	it("rejects metatables, cycles, mixed tables, holes and bad keys", function()
		expect(problem(setmetatable({}, {}))):toContain("metatable")
		local cycle = {}
		cycle.self = cycle
		expect(problem(cycle)):toContain("references itself")
		expect(problem({ 1, 2, x = 3 })):toContain("mixes array indices and string keys")
		expect(problem({ [1] = 1, [3] = 3 })):toContain("array with holes")
		expect(problem({ [0] = 1 })):toContain("non-positive-integer number key 0")
		expect(problem({ [1.5] = 1 })):toContain("non-positive-integer number key 1.5")
		expect(problem({ [true] = 1 })):toContain("boolean key")
	end)
end)

describe("Storable.isFiniteNumber", function()
	it("is true only for finite numbers", function()
		expect(Storable.isFiniteNumber(1.5)):toBe(true)
		expect(Storable.isFiniteNumber(0 / 0)):toBe(false)
		expect(Storable.isFiniteNumber(math.huge)):toBe(false)
		expect(Storable.isFiniteNumber("1")):toBe(false)
	end)
end)
