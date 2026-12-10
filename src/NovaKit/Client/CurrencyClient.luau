--!strict
--[[
	CurrencyClient (client)

	Read-only balances for UI. The server (CurrencyService) is the only thing that changes
	them; CanAfford here is only for things like greying out a button.

		CurrencyClient.Observe("Coins", function(balance)
			coinsLabel.Text = tostring(balance)
		end)
]]

local PlayerData = require(script.Parent.PlayerData)
local ReplicatedState = require(script.Parent.ReplicatedState)

local CurrencyClient = {}

--[=[
	The data key CurrencyService stores balances under. Change it only if the server's
	CurrencyService was created with a different `Key`.
]=]
CurrencyClient.Key = "Currencies"

--[=[ Current balance, or nil before data has arrived. ]=]
function CurrencyClient.Get(name: string): number?
	local value = PlayerData:Get({ CurrencyClient.Key, name })
	return if type(value) == "number" then value else nil
end

--[=[
	Calls `callback(balance, oldBalance)` with the current balance once data is available,
	then on every change. A missing balance is reported as 0.
]=]
function CurrencyClient.Observe(
	name: string,
	callback: (balance: number, oldBalance: number?) -> ()
): ReplicatedState.Connection
	return PlayerData:Observe({ CurrencyClient.Key, name }, function(value, oldValue)
		callback(if type(value) == "number" then value else 0, if type(oldValue) == "number" then oldValue else nil)
	end)
end

--[=[ UI hint only; the server decides. ]=]
function CurrencyClient.CanAfford(name: string, amount: number): boolean
	local balance = CurrencyClient.Get(name)
	return balance ~= nil and balance >= amount
end

--[=[ UI hint only; true when every listed cost is affordable. ]=]
function CurrencyClient.CanAffordAll(costs: { [string]: number }): boolean
	for name, amount in costs do
		if not CurrencyClient.CanAfford(name, amount) then
			return false
		end
	end
	return true
end

return CurrencyClient
