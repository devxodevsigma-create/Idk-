--!strict
--[[
	CurrencyService

	Server-authoritative balances for any number of currencies. Balances live in player data
	under one key (default "Currencies"), are saved by DataService and replicated to the
	owning client (read them there with CurrencyClient).

		local Currency = CurrencyService.new(Data, {
			Coins = { Leaderstat = true },
			Gems = { Integer = true, Max = 1e9 },
		})

		Currency:Add(player, "Coins", 25, "Click")
		if Currency:Spend(player, "Coins", 100, "Upgrade") then
			-- grant the upgrade
		end
		Currency:SpendMany(player, { Coins = 1000, Gems = 5 }, "Pet") -- all or nothing

	Safety
	  - Every check-and-write happens in one step with no yields, so two purchases running at
	    once can never spend the same coins, and balances never go below zero.
	  - AddMany/SpendMany write every balance before any listener runs, so a listener that
	    changes a balance can't have its change overwritten by the rest of the batch.
	  - Amounts must be finite and non-negative (and whole for Integer currencies). Breaking
	    that is a bug in the calling code, so it raises an error instead of being ignored.
	  - Balances are capped at Max (default 1e308) instead of overflowing to infinity.
	  - Values are plain Luau numbers (doubles): exact for whole numbers up to 2^53 (about
	    9e15), then accurate to about 15 significant digits, which is far beyond what a
	    display such as "1.23Qa" shows.

	Changed fires (player, currency, newBalance, delta, reason) after every change. `reason`
	is whatever string the caller passed (useful for analytics later).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local NovaKit = ReplicatedStorage.NovaKit
local Path = require(NovaKit.Path)
local Signal = require(NovaKit.Packages.Signal)
local Trove = require(NovaKit.Packages.Trove)

local DataService = require(script.Parent.DataService)

export type Definition = {
	Default: number?, -- starting balance (default 0)
	Max: number?, -- highest possible balance (default 1e308)
	Integer: boolean?, -- only whole amounts
	Leaderstat: boolean?, -- show in the player list
}

export type Options = {
	Key: string?, -- data key for the balances table (default "Currencies")
	LeaderstatInterval: number?, -- seconds between player-list refreshes (default 0.5)
}

export type CurrencyService = {
	Changed: Signal.Signal<Player, string, number, number, string?>,
	Get: (self: CurrencyService, player: Player, currency: string) -> number?,
	CanAfford: (self: CurrencyService, player: Player, currency: string, amount: number) -> boolean,
	CanAffordAll: (self: CurrencyService, player: Player, costs: { [string]: number }) -> boolean,
	Add: (self: CurrencyService, player: Player, currency: string, amount: number, reason: string?) -> number?,
	AddMany: (self: CurrencyService, player: Player, amounts: { [string]: number }, reason: string?) -> boolean,
	Spend: (self: CurrencyService, player: Player, currency: string, amount: number, reason: string?) -> boolean,
	SpendMany: (self: CurrencyService, player: Player, costs: { [string]: number }, reason: string?) -> boolean,
	Set: (self: CurrencyService, player: Player, currency: string, balance: number, reason: string?) -> boolean,
	Destroy: (self: CurrencyService) -> (),
}

type Currency = {
	name: string,
	default: number,
	max: number,
	integer: boolean,
	leaderstat: boolean,
	segments: Path.Segments,
}

type Step = {
	currency: Currency,
	old: number,
	new: number,
}

type Internal = {
	Changed: Signal.Signal<Player, string, number, number, string?>,
	_data: DataService.DataService<any>,
	_key: string,
	_defaults: { [string]: number },
	_currencies: { [string]: Currency },
	_stats: { [Player]: { [string]: NumberValue } },
	_ownedFolders: { [Player]: Folder },
	_dirtyStats: { [Player]: { [string]: boolean } },
	_statInterval: number,
	_statElapsed: number,
	_trove: Trove.Trove,
}

local DEFAULT_MAX = 1e308
local DEFAULT_KEY = "Currencies"

local CurrencyService = {}
CurrencyService.__index = CurrencyService

local function isFinite(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function getCurrency(self: Internal, name: string): Currency
	local currency = self._currencies[name]
	if currency == nil then
		error(`[NovaKit.CurrencyService] unknown currency "{tostring(name)}"`, 3)
	end
	return currency
end

local function checkAmount(currency: Currency, amount: number)
	if not isFinite(amount) or amount < 0 then
		error(
			`[NovaKit.CurrencyService] {currency.name} amount must be a finite number >= 0, got {tostring(amount)}`,
			3
		)
	end
	if currency.integer and amount % 1 ~= 0 then
		error(`[NovaKit.CurrencyService] {currency.name} only accepts whole amounts, got {amount}`, 3)
	end
end

local function balanceOf(self: Internal, player: Player, currency: Currency): number?
	local value = self._data:Get(player, currency.segments)
	return if type(value) == "number" then value else nil
end

local function markStat(self: Internal, player: Player, currency: Currency)
	if not currency.leaderstat then
		return
	end
	local dirty = self._dirtyStats[player]
	if dirty == nil then
		dirty = {}
		self._dirtyStats[player] = dirty
	end
	(dirty :: { [string]: boolean })[currency.name] = true
end

-- Writes a balance that the caller has already validated. No yields between the caller's
-- check and this write.
local function write(self: Internal, player: Player, currency: Currency, old: number, new: number, reason: string?)
	if new == old then
		return
	end
	self._data:Set(player, currency.segments, new)
	markStat(self, player, currency)
	self.Changed:Fire(player, currency.name, new, new - old, reason)
end

-- Writes every balance of a batch in one DataService write, then reports the changes.
-- Writing them one at a time would run listeners in between, and a listener that changed a
-- later currency of the batch would have that change overwritten by the planned value.
local function writeBatch(self: Internal, player: Player, plan: { Step }, reason: string?)
	local changes: { Step } = {}
	for _, step in plan do
		if step.new ~= step.old then
			table.insert(changes, step)
		end
	end
	if #changes == 0 then
		return
	end
	self._data:Update(player, { self._key }, function(balances)
		for _, step in changes do
			balances[step.currency.name] = step.new
		end
		return balances
	end)
	for _, step in changes do
		markStat(self, player, step.currency)
	end
	for _, step in changes do
		self.Changed:Fire(player, step.currency.name, step.new, step.new - step.old, reason)
	end
end

-- The balances table itself could have been overwritten by old code or a bad migration.
local function repairContainer(self: Internal, player: Player)
	local container = self._data:Get(player, { self._key })
	if type(container) ~= "table" or container[1] ~= nil then
		warn(
			`[NovaKit.CurrencyService] {player.Name}'s saved {self._key} was not a table of balances; reset to defaults`
		)
		self._data:Set(player, { self._key }, table.clone(self._defaults))
	end
end

local function sanitize(self: Internal, player: Player, currency: Currency)
	local value = self._data:Get(player, currency.segments)
	local fixed: number? = nil
	if not isFinite(value) then
		fixed = currency.default
	elseif value < 0 then
		fixed = 0
	elseif value > currency.max then
		fixed = currency.max
	elseif currency.integer and value % 1 ~= 0 then
		fixed = math.floor(value)
	end
	if fixed ~= nil then
		warn(
			`[NovaKit.CurrencyService] {player.Name}'s saved {currency.name} was {tostring(value)}; corrected to {fixed}`
		)
		self._data:Set(player, currency.segments, fixed)
	end
end

local function setupLeaderstats(self: Internal, player: Player)
	local values: { [string]: NumberValue } = {}
	local folder: Instance? = player:FindFirstChild("leaderstats")
	if folder == nil then
		local newFolder = Instance.new("Folder")
		newFolder.Name = "leaderstats"
		newFolder.Parent = player
		self._ownedFolders[player] = newFolder
		folder = newFolder
	end
	for name, currency in self._currencies do
		if currency.leaderstat then
			local value = Instance.new("NumberValue")
			value.Name = name
			value.Value = balanceOf(self, player, currency) or currency.default
			value.Parent = folder
			values[name] = value
		end
	end
	self._stats[player] = values
end

local function teardownLeaderstats(self: Internal, player: Player)
	local values = self._stats[player]
	self._stats[player] = nil
	self._dirtyStats[player] = nil
	if values then
		for _, value in values do
			value:Destroy()
		end
	end
	local folder = self._ownedFolders[player]
	self._ownedFolders[player] = nil
	if folder and #folder:GetChildren() == 0 then
		folder:Destroy()
	end
end

local function flushStats(self: Internal)
	for player, names in self._dirtyStats do
		local values = self._stats[player]
		if values then
			for name in names do
				local value = values[name]
				local balance = balanceOf(self, player, self._currencies[name])
				if value and balance then
					value.Value = balance
				end
			end
		end
	end
	table.clear(self._dirtyStats)
end

--[=[
	Creates the service and registers its data key with `data`. Must be called before
	`data:Start()`.
]=]
function CurrencyService.new(
	data: DataService.DataService<any>,
	definitions: { [string]: Definition },
	options: Options?
): CurrencyService
	local key = if options and options.Key then options.Key else DEFAULT_KEY
	local statInterval = if options and options.LeaderstatInterval then options.LeaderstatInterval else 0.5

	local currencies: { [string]: Currency } = {}
	local defaults: { [string]: number } = {}
	local anyLeaderstat = false

	for name, definition in definitions do
		assert(type(name) == "string" and name ~= "", "[NovaKit.CurrencyService] currency names must be strings")
		local max = definition.Max or DEFAULT_MAX
		local default = definition.Default or 0
		local integer = definition.Integer == true
		assert(isFinite(max) and max >= 0, `[NovaKit.CurrencyService] {name}.Max must be a finite number >= 0`)
		assert(
			isFinite(default) and default >= 0 and default <= max,
			`[NovaKit.CurrencyService] {name}.Default must be between 0 and Max`
		)
		assert(not integer or default % 1 == 0, `[NovaKit.CurrencyService] {name}.Default must be whole`)

		currencies[name] = {
			name = name,
			default = default,
			max = max,
			integer = integer,
			leaderstat = definition.Leaderstat == true,
			segments = table.freeze({ key, name } :: Path.Segments),
		}
		defaults[name] = default
		anyLeaderstat = anyLeaderstat or definition.Leaderstat == true
	end

	data:RegisterKey(key, defaults, { Replicate = true })

	local self: Internal = {
		Changed = Signal.new(),
		_data = data,
		_key = key,
		_defaults = defaults,
		_currencies = currencies,
		_stats = {},
		_ownedFolders = {},
		_dirtyStats = {},
		_statInterval = statInterval,
		_statElapsed = 0,
		_trove = Trove.new() :: any, -- the old type solver can't match Trove's generic methods to themselves
	}

	self._trove:Add(data:ObservePlayers(function(player)
		repairContainer(self, player)
		for _, currency in currencies do
			sanitize(self, player, currency)
		end
		if not anyLeaderstat then
			return nil
		end
		setupLeaderstats(self, player)
		return function()
			teardownLeaderstats(self, player)
		end
	end))

	if anyLeaderstat then
		self._trove:Connect(RunService.Heartbeat, function(deltaTime: number)
			self._statElapsed += deltaTime
			if self._statElapsed >= self._statInterval and next(self._dirtyStats) ~= nil then
				self._statElapsed = 0
				flushStats(self)
			end
		end)
		self._trove:Connect(Players.PlayerRemoving, function(player: Player)
			self._dirtyStats[player] = nil
		end)
	end

	return (setmetatable(self, CurrencyService) :: any) :: CurrencyService
end

--[=[ The player's balance, or nil when their data isn't loaded. ]=]
function CurrencyService.Get(self: Internal, player: Player, name: string): number?
	return balanceOf(self, player, getCurrency(self, name))
end

--[=[ True when the player's data is loaded and the balance covers `amount`. ]=]
function CurrencyService.CanAfford(self: Internal, player: Player, name: string, amount: number): boolean
	local currency = getCurrency(self, name)
	checkAmount(currency, amount)
	local balance = balanceOf(self, player, currency)
	return balance ~= nil and balance >= amount
end

--[=[ True when every cost in `costs` ({ Coins = 100, Gems = 2 }) is covered. ]=]
function CurrencyService.CanAffordAll(self: Internal, player: Player, costs: { [string]: number }): boolean
	for name, amount in costs do
		local currency = getCurrency(self, name)
		checkAmount(currency, amount)
		local balance = balanceOf(self, player, currency)
		if balance == nil or balance < amount then
			return false
		end
	end
	return true
end

--[=[
	Adds `amount` (capped at Max) and returns the new balance, or nil when the player's data
	isn't loaded.
]=]
function CurrencyService.Add(self: Internal, player: Player, name: string, amount: number, reason: string?): number?
	local currency = getCurrency(self, name)
	checkAmount(currency, amount)
	local balance = balanceOf(self, player, currency)
	if balance == nil then
		return nil
	end
	local new = math.min(balance + amount, currency.max)
	write(self, player, currency, balance, new, reason)
	return new
end

--[=[
	Adds several currencies at once ({ Coins = 50, Gems = 1 }). Every amount is validated
	before anything changes. Returns false when the data isn't loaded.
]=]
function CurrencyService.AddMany(
	self: Internal,
	player: Player,
	amounts: { [string]: number },
	reason: string?
): boolean
	local plan: { Step } = {}
	for name, amount in amounts do
		local currency = getCurrency(self, name)
		checkAmount(currency, amount)
		local balance = balanceOf(self, player, currency)
		if balance == nil then
			return false
		end
		table.insert(plan, { currency = currency, old = balance, new = math.min(balance + amount, currency.max) })
	end
	writeBatch(self, player, plan, reason)
	return true
end

--[=[
	Removes `amount` if the player can afford it. Returns false (and changes nothing) when
	they can't or their data isn't loaded.
]=]
function CurrencyService.Spend(self: Internal, player: Player, name: string, amount: number, reason: string?): boolean
	local currency = getCurrency(self, name)
	checkAmount(currency, amount)
	local balance = balanceOf(self, player, currency)
	if balance == nil or balance < amount then
		return false
	end
	write(self, player, currency, balance, balance - amount, reason)
	return true
end

--[=[
	Spends several currencies at once ({ Coins = 1000, Gems = 5 }). Either every cost is paid
	or nothing changes.
]=]
function CurrencyService.SpendMany(
	self: Internal,
	player: Player,
	costs: { [string]: number },
	reason: string?
): boolean
	local plan: { Step } = {}
	for name, amount in costs do
		local currency = getCurrency(self, name)
		checkAmount(currency, amount)
		local balance = balanceOf(self, player, currency)
		if balance == nil or balance < amount then
			return false
		end
		table.insert(plan, { currency = currency, old = balance, new = balance - amount })
	end
	writeBatch(self, player, plan, reason)
	return true
end

--[=[
	Sets the balance directly (admin tools, resets). Must be between 0 and Max.
]=]
function CurrencyService.Set(self: Internal, player: Player, name: string, balance: number, reason: string?): boolean
	local currency = getCurrency(self, name)
	checkAmount(currency, balance)
	if balance > currency.max then
		error(`[NovaKit.CurrencyService] {name} balance {balance} is above Max ({currency.max})`, 2)
	end
	local old = balanceOf(self, player, currency)
	if old == nil then
		return false
	end
	write(self, player, currency, old, balance, reason)
	return true
end

function CurrencyService.Destroy(self: Internal)
	self._trove:Destroy()
	for player in table.clone(self._stats) do
		teardownLeaderstats(self, player)
	end
	self.Changed:Destroy()
end

return CurrencyService
