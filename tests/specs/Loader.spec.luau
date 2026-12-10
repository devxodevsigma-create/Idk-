--!nocheck
local ServerScriptService = game:GetService("ServerScriptService")
local Loader = require(game:GetService("ReplicatedStorage").NovaKit.Loader)

local folderCount = 0
local function newFolder()
	folderCount += 1
	local folder = Instance.new("Folder")
	folder.Name = `LoaderTest{folderCount}`
	folder.Parent = ServerScriptService
	H.onCleanup(function()
		folder:Destroy()
	end)
	return folder
end

local function logModule(name)
	return "local M = {}\n"
		.. 'function M.Init() table.insert(shared.loaderLog, "'
		.. name
		.. '.Init") end\n'
		.. 'function M:Start() table.insert(shared.loaderLog, "'
		.. name
		.. '.Start") end\n'
		.. "return M"
end

describe("Loader.Run", function()
	it("runs every Init in name order, then every Start", function()
		local log = {}
		local modules = {
			B = {
				Init = function()
					table.insert(log, "B.Init")
				end,
				Start = function()
					table.insert(log, "B.Start")
				end,
			},
			A = {
				Init = function()
					table.insert(log, "A.Init")
				end,
				Start = function()
					table.insert(log, "A.Start")
				end,
			},
			C = {
				Start = function()
					task.wait(1)
					table.insert(log, "C.Start finished")
				end,
			},
			D = {}, -- neither method
		}
		local result = Loader.Run(modules)
		expect(log):toEqual({ "A.Init", "B.Init", "A.Start", "B.Start" })
		expect(result.A):toBe(modules.A)
		expect(result.D):toBe(modules.D)
		H.wait(2)
		expect(log[5]):toBe("C.Start finished")
	end)

	it("orders a table of modules by name, not by table order", function()
		local names =
			{ "Zeta", "alpha", "Mid", "Beta", "Omega", "Delta", "Kappa", "Gamma", "Epsilon", "Iota", "Theta", "Lambda" }
		local modules = {}
		local order = {}
		for _, name in names do
			modules[name] = {
				Init = function()
					table.insert(order, name)
				end,
			}
		end
		Loader.Run(modules)
		local sorted = table.clone(names)
		table.sort(sorted)
		expect(order):toEqual(sorted)
	end)

	it("passes the module as self", function()
		local module = {}
		local seenInit, seenStart
		function module:Init()
			seenInit = self
		end
		function module.Start(self)
			seenStart = self
		end
		Loader.Run({ Module = module })
		expect(seenInit):toBe(module)
		expect(seenStart):toBe(module)
	end)

	it("reports a failing module by name and keeps going", function()
		local ran = {}
		Loader.Run({
			Broken = {
				Init = function()
					error("init exploded")
				end,
				Start = function()
					error("start exploded")
				end,
			},
			Fine = {
				Init = function()
					table.insert(ran, "Init")
				end,
				Start = function()
					table.insert(ran, "Start")
				end,
			},
		})
		expect(ran):toEqual({ "Init", "Start" })
		expect(H.warned("Broken Init failed")):toBe(true)
		expect(H.warned("init exploded")):toBe(true)
		expect(H.warned("Broken Start failed")):toBe(true)
	end)

	it("warns when an Init yields for too long", function()
		Loader.Run({
			Quick = {
				Init = function()
					task.wait(1)
				end,
			},
		})
		expect(H.warned("Init is still running")):toBe(false)
		Loader.Run({
			Slow = {
				Init = function()
					task.wait(6)
				end,
			},
		})
		expect(H.warned("Slow Init is still running after 5s")):toBe(true)
	end)

	it("requires the ModuleScripts in a folder, in name order", function()
		shared.loaderLog = {}
		local folder = newFolder()
		H.createModule(folder, "Zeta", logModule("Zeta"))
		H.createModule(folder, "Alpha", logModule("Alpha"))
		local nested = Instance.new("Folder")
		nested.Name = "Nested"
		nested.Parent = folder
		H.createModule(nested, "Inner", logModule("Inner"))

		local modules = Loader.Run(folder)
		expect(shared.loaderLog):toEqual({ "Alpha.Init", "Zeta.Init", "Alpha.Start", "Zeta.Start" })
		expect(modules.Alpha).never:toBeNil()
		expect(modules.Inner):toBeNil()
	end)

	it("includes descendants with deep = true", function()
		shared.loaderLog = {}
		local folder = newFolder()
		H.createModule(folder, "Top", logModule("Top"))
		local nested = Instance.new("Folder")
		nested.Name = "Nested"
		nested.Parent = folder
		H.createModule(nested, "Inner", logModule("Inner"))

		local modules = Loader.Run(folder, true)
		expect(modules.Inner).never:toBeNil()
		expect(modules.Top).never:toBeNil()
		expect(#shared.loaderLog):toBe(4)
	end)

	it("skips modules that fail to load and names them", function()
		shared.loaderLog = {}
		local folder = newFolder()
		H.createModule(folder, "Broken", [[error("cannot load")]])
		H.createModule(folder, "Good", logModule("Good"))
		local modules = Loader.Run(folder)
		expect(modules.Good).never:toBeNil()
		expect(modules.Broken):toBeNil()
		expect(H.warned("failed to require")):toBe(true)
		expect(H.warned("Broken")):toBe(true)
		expect(shared.loaderLog):toEqual({ "Good.Init", "Good.Start" })
	end)
end)
