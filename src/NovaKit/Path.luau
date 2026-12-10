--!strict
--[[
	Path

	Addresses a value inside nested data tables. Shared by the server data layer and the
	client mirror so both sides interpret paths identically.

	A path is either:
	  - a dot-separated string: "Currencies.Coins"  (every segment is a string key)
	  - an array of keys:       {"Inventory", 3, "Level"}  (use this form for array indices)

	String paths are parsed once and cached as frozen arrays, so passing the same literal
	every frame does not allocate.
]]

export type Key = string | number
export type Segments = { Key }
export type Path = string | Segments

local Path = {}

local MAX_CACHE = 2048

local cache: { [string]: Segments } = {}
local cacheSize = 0

local function invalid(path: any, reason: string): never
	error(`[NovaKit.Path] invalid path {tostring(path)}: {reason}`, 3)
end

local function checkSegment(path: any, segment: any)
	local kind = type(segment)
	if kind == "string" then
		if segment == "" then
			invalid(path, "empty segment")
		end
	elseif kind == "number" then
		if segment ~= segment or segment < 1 or segment % 1 ~= 0 or segment == math.huge then
			invalid(path, `numeric segment must be a positive integer, got {segment}`)
		end
	else
		invalid(path, `segment must be a string or number, got {kind}`)
	end
end

--[=[
	Converts a path to its segment array. String paths return a cached, frozen array;
	array paths are validated and returned as-is (the caller keeps ownership).
]=]
function Path.parse(path: Path): Segments
	if type(path) == "string" then
		local cached = cache[path]
		if cached then
			return cached
		end
		if path == "" then
			invalid(path, "empty string")
		end
		local segments: Segments = string.split(path, ".") :: any
		for _, segment in segments do
			checkSegment(path, segment)
		end
		table.freeze(segments)
		if cacheSize < MAX_CACHE then
			cache[path] = segments
			cacheSize += 1
		end
		return segments
	elseif type(path) == "table" then
		if #path == 0 then
			invalid(path, "empty array")
		end
		for _, segment in path do
			checkSegment(path, segment)
		end
		return path
	end
	return invalid(path, `expected string or array, got {type(path)}`)
end

--[=[
	Returns a segment array that is safe to keep: frozen arrays are returned directly,
	caller-owned arrays are copied and frozen.
]=]
function Path.own(segments: Segments): Segments
	if table.isfrozen(segments) then
		return segments
	end
	return table.freeze(table.clone(segments))
end

--[=[
	Reads the value at `segments` inside `root`. Returns nil when any part is missing.
]=]
function Path.get(root: any, segments: Segments): any
	local node = root
	for i = 1, #segments do
		if type(node) ~= "table" then
			return nil
		end
		node = node[segments[i]]
	end
	return node
end

--[=[
	True when `ancestor` equals `path` or is a prefix of it.
]=]
function Path.isPrefix(ancestor: Segments, path: Segments): boolean
	local count = #ancestor
	if count > #path then
		return false
	end
	for i = 1, count do
		if ancestor[i] ~= path[i] then
			return false
		end
	end
	return true
end

--[=[
	True when a write to one path can change the value seen at the other
	(equal paths, ancestors or descendants).
]=]
function Path.overlaps(a: Segments, b: Segments): boolean
	return Path.isPrefix(a, b) or Path.isPrefix(b, a)
end

--[=[
	A string that identifies the path exactly, for use as a table key. Unlike toString,
	{ "Inventory", 1 } and "Inventory.1" get different keys, and so do { "a.b" } and "a.b".
]=]
function Path.key(segments: Segments): string
	local parts = table.create(#segments)
	for i, segment in segments do
		local text = tostring(segment)
		parts[i] = `{if type(segment) == "number" then "#" else "$"}{#text}:{text}`
	end
	return table.concat(parts)
end

function Path.toString(segments: Segments): string
	local parts = table.create(#segments)
	for i, segment in segments do
		parts[i] = tostring(segment)
	end
	return table.concat(parts, ".")
end

return Path
