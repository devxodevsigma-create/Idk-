--!strict
-- Client demo: shows replicated data in the Output window and talks to the Shop service.
-- Press Play in Studio and watch the Output. (Without a UI on purpose: it only shows the
-- data flow. Bind the same calls to your buttons.)

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local NovaKit = ReplicatedStorage:WaitForChild("NovaKit")
local CurrencyClient = require(NovaKit.Client.CurrencyClient)
local Net = require(NovaKit.Net)
local PlayerData = require(NovaKit.Client.PlayerData)

CurrencyClient.Observe("Coins", function(coins)
	print(`[Example] Coins: {coins}`)
end)

PlayerData:Observe("Inventory", function(inventory)
	if inventory then
		print(`[Example] Inventory has {#inventory} item(s)`)
	end
end)

if not PlayerData:WaitForReady(30) then
	warn("[Example] player data did not arrive")
	return
end

-- Only the keys the server replicates are here: LastLogin and DataService's own keys stay
-- on the server.
local keys = {}
for key in PlayerData:Get() do
	table.insert(keys, key)
end
table.sort(keys)
print(`[Example] Replicated keys: {table.concat(keys, ", ")}`)

local redeemed, message = Net.Function("RedeemCode"):InvokeServer("launch")
print(`[Example] Redeem LAUNCH: {redeemed} ({message})`)

local click = Net.Event("Click")
for _ = 1, 5 do
	click:FireServer()
	task.wait(0.2)
end

local bought, result = Net.Function("Buy"):InvokeServer("Sword")
print(`[Example] Buy Sword: {bought} ({result})`)

-- CanAfford on the client is only a hint for the UI (e.g. greying out a button).
-- Replicated data arrives a moment after the server changes it.
task.wait(0.5)
local shieldCost = { Coins = 200, Gems = 2 }
print(`[Example] Can afford a Shield: {CurrencyClient.CanAffordAll(shieldCost)}`)
