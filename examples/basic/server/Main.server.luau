--!strict
-- Server entry point: requires every module in Services, runs their Init, then their Start.

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Loader = require(ReplicatedStorage.NovaKit.Loader)

Loader.Run(script.Parent.Services)
