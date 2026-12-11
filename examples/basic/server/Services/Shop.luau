--!strict
-- Gameplay built on the services: a click reward, one-time codes and a small shop.
-- Every request comes from an untrusted client, so arguments are checked by Net and the
-- server decides prices and rewards.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Net = require(ReplicatedStorage.NovaKit.Net)

local Currency = require(script.Parent.Currency)
local Data = require(script.Parent.Data)

local CLICK_REWARD = 1

local CODES: { [string]: { [string]: number } } = {
	LAUNCH = { Coins = 500 },
	GEMS = { Gems = 5 },
}

local ITEMS: { [string]: { [string]: number } } = {
	Sword = { Coins = 300 },
	Shield = { Coins = 200, Gems = 2 },
}

local itemIds = {}
for id in ITEMS do
	table.insert(itemIds, id)
end

local Shop = {}

function Shop.Init()
	Net.OnServerEvent("Click", {}, function(player)
		if Currency:Add(player, "Coins", CLICK_REWARD, "Click") then
			Data:Increment(player, "Clicks", 1)
		end
	end, { RateLimit = 10 })

	Net.OnServerInvoke("RedeemCode", { Net.String(20) }, function(player, code: string)
		local key = string.upper(code)
		local reward = CODES[key]
		if reward == nil then
			return false, "Unknown code"
		end
		if not Data:ClaimOnce(player, `Code:{key}`) then
			return false, "Already redeemed"
		end
		Currency:AddMany(player, reward, `Code:{key}`)
		return true, "Redeemed"
	end, { RateLimit = 2 })

	Net.OnServerInvoke("Buy", { Net.OneOf(itemIds) }, function(player, itemId: string)
		if not Currency:SpendMany(player, ITEMS[itemId], `Buy:{itemId}`) then
			return false, "Not enough currency"
		end
		Data:Insert(player, "Inventory", { Id = itemId, Level = 1 })
		return true, "Bought"
	end, { RateLimit = 4 })
end

function Shop.Start()
	-- Example of server-only data: record when each player's data was loaded.
	Data:ObservePlayers(function(player)
		Data:Set(player, "LastLogin", os.time())
		return nil
	end)
end

return Shop
