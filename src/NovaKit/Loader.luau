--!strict
--[[
	Loader

	The whole "framework": require a set of modules, call Init on each one in order, then
	Start on each one in its own thread.

		-- ServerScriptService/Server/init.server.luau
		Loader.Run(script.Services)

	Conventions
	  - Init: set up the module's own state and connections. Must not yield and should not
	    call into other modules (their Init may not have run yet).
	  - Start: everything else. Runs after every Init has finished; may yield.
	  - Modules depend on each other with plain `require`. There is no dependency injection.
	  - Init and Start are optional and may be written as `M.Init()` or `M:Init()`.

	Modules run in name order so start-up is the same every time. A module that errors is
	reported with its name and the others keep going.
]]

local Loader = {}

local INIT_WARN_SECONDS = 5

type Entry = { name: string, key: string, module: any }

local function traceback(message: any): string
	return debug.traceback(tostring(message), 2)
end

local function byName(a: Entry, b: Entry): boolean
	return a.name < b.name
end

local function getMethod(module: any, key: string): ((any) -> ...any)?
	if type(module) ~= "table" then
		return nil
	end
	-- Some objects error on unknown keys (strict metatables), so look it up safely.
	local ok, value = pcall(function()
		return module[key]
	end)
	if ok and type(value) == "function" then
		return value
	end
	return nil
end

local function collect(container: Instance, deep: boolean): { Entry }
	local candidates: { Instance } = if deep then container:GetDescendants() else container:GetChildren()
	local entries: { Entry } = {}
	for _, child in candidates do
		if child:IsA("ModuleScript") then
			local ok, result = pcall(require, child)
			if ok then
				table.insert(entries, { name = child:GetFullName(), key = child.Name, module = result })
			else
				warn(`[NovaKit.Loader] failed to require {child:GetFullName()}: {result}`)
			end
		end
	end
	table.sort(entries, byName)
	return entries
end

local function runInit(entry: Entry)
	local init = getMethod(entry.module, "Init")
	if not init then
		return
	end
	local finished = false
	local watchdogRan = false
	local watchdog = task.delay(INIT_WARN_SECONDS, function()
		watchdogRan = true
		if not finished then
			warn(
				`[NovaKit.Loader] {entry.name} Init is still running after {INIT_WARN_SECONDS}s; Init should not yield`
			)
		end
	end)
	local ok, err = xpcall(init, traceback, entry.module)
	finished = true
	if not watchdogRan then
		task.cancel(watchdog)
	end
	if not ok then
		warn(`[NovaKit.Loader] {entry.name} Init failed: {err}`)
	end
end

local function runStart(entry: Entry)
	local start = getMethod(entry.module, "Start")
	if not start then
		return
	end
	task.spawn(function()
		local ok, err = xpcall(start, traceback, entry.module)
		if not ok then
			warn(`[NovaKit.Loader] {entry.name} Start failed: {err}`)
		end
	end)
end

--[=[
	Runs the lifecycle for:
	  - every ModuleScript directly inside `source` (pass `deep = true` to include descendants), or
	  - a table of already-required modules, e.g. `{ Data = Data, Shop = Shop }`.

	Returns after every Init has run; Start calls are spawned. The returned table maps each
	module's name to what it returned.
]=]
function Loader.Run(source: Instance | { [string]: any }, deep: boolean?): { [string]: any }
	local entries: { Entry }
	if typeof(source) == "Instance" then
		entries = collect(source, deep == true)
	else
		entries = {}
		for name, module in source :: { [string]: any } do
			table.insert(entries, { name = name, key = name, module = module })
		end
		table.sort(entries, byName)
	end

	for _, entry in entries do
		runInit(entry)
	end
	for _, entry in entries do
		runStart(entry)
	end

	local modules = {}
	for _, entry in entries do
		modules[entry.key] = entry.module
	end
	return modules
end

return Loader
