--!strict
--[[
	Storable

	Checks that a value can be saved by DataStores (and therefore by ProfileStore) without
	the whole profile failing to save. Run on every write by DataService so a bug is caught
	at the line that caused it instead of surfacing later as a failed save.

	Rejected:
	  - NaN and +/-inf (cannot be JSON encoded)
	  - strings or keys that are not valid UTF-8 (DataStores reject them)
	  - Instances, userdata (Vector3, CFrame...), vectors, functions, threads
	  - tables that mix array and dictionary keys, arrays with holes, non-string/
	    non-integer keys, and tables that reference themselves
]]

local Storable = {}

local function describe(where: string): string
	return if where == "" then "value" else where
end

local function check(value: any, where: string, visiting: { [any]: boolean }): string?
	local kind = type(value)

	if kind == "number" then
		if value ~= value then
			return `{describe(where)} is NaN`
		elseif value == math.huge or value == -math.huge then
			return `{describe(where)} is infinite`
		end
		return nil
	elseif kind == "string" then
		if utf8.len(value) == nil then
			return `{describe(where)} is not valid UTF-8`
		end
		return nil
	elseif kind == "boolean" or kind == "nil" or kind == "buffer" then
		return nil
	elseif kind ~= "table" then
		return `{describe(where)} has unsupported type {typeof(value)}`
	end

	if visiting[value] then
		return `{describe(where)} references itself`
	end
	if getmetatable(value) ~= nil then
		return `{describe(where)} has a metatable (objects can't be saved)`
	end
	visiting[value] = true

	local count = 0
	local hasString = false
	local hasNumber = false

	for key, child in value do
		count += 1
		local keyKind = type(key)
		local childWhere: string
		if keyKind == "string" then
			hasString = true
			if utf8.len(key) == nil then
				visiting[value] = nil
				return `{describe(where)} has a key that is not valid UTF-8`
			end
			childWhere = if where == "" then key else `{where}.{key}`
		elseif keyKind == "number" then
			hasNumber = true
			if key ~= key or key < 1 or key % 1 ~= 0 or key == math.huge then
				visiting[value] = nil
				return `{describe(where)} has a non-positive-integer number key {key}`
			end
			childWhere = `{where}[{key}]`
		else
			visiting[value] = nil
			return `{describe(where)} has a {typeof(key)} key (only strings and array indices can be saved)`
		end

		local problem = check(child, childWhere, visiting)
		if problem then
			visiting[value] = nil
			return problem
		end
	end

	visiting[value] = nil

	if hasString and hasNumber then
		return `{describe(where)} mixes array indices and string keys`
	elseif hasNumber and #value ~= count then
		return `{describe(where)} is an array with holes`
	end
	return nil
end

--[=[
	Returns true when `value` can be saved, or false plus a message naming the first problem.
]=]
function Storable.check(value: any): (boolean, string?)
	local problem = check(value, "", {})
	if problem then
		return false, problem
	end
	return true, nil
end

--[=[
	True for numbers that can be saved (not NaN, not infinite).
]=]
function Storable.isFiniteNumber(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

return Storable
