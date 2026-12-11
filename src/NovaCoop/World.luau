--!strict
--[[
	World

	Small spatial helpers shared by NovaCoop: where an instance is, how far a point is from it,
	whether a point is inside a zone part, a player's root part, and moving a character to a spot.
	Works on both server and client.

		if World.isInside(zonePart, root.Position) then ... end
		World.placeCharacter(player, exitPart, true) -- random spot on top of exitPart
]]

local World = {}

-- How far above a part's top surface a moved character's root part is placed.
local STAND_HEIGHT = 3

--[=[
	World position of a BasePart, Model (its pivot) or Attachment. Nil for anything else.
]=]
function World.positionOf(instance: Instance): Vector3?
	if instance:IsA("BasePart") then
		return instance.Position
	elseif instance:IsA("Model") then
		return instance:GetPivot().Position
	elseif instance:IsA("Attachment") then
		return instance.WorldPosition
	end
	return nil
end

--[=[
	World CFrame of a BasePart, Model (its pivot) or Attachment. Nil for anything else.
]=]
function World.cframeOf(instance: Instance): CFrame?
	if instance:IsA("BasePart") then
		return instance.CFrame
	elseif instance:IsA("Model") then
		return instance:GetPivot()
	elseif instance:IsA("Attachment") then
		return instance.WorldCFrame
	end
	return nil
end

--[=[
	True when `point` lies inside the box of `zone` (rotation respected). Zones are usually
	invisible, non-colliding parts tall enough to contain a standing character.
]=]
function World.isInside(zone: BasePart, point: Vector3): boolean
	local relative = zone.CFrame:PointToObjectSpace(point)
	local half = zone.Size / 2
	return math.abs(relative.X) <= half.X and math.abs(relative.Y) <= half.Y and math.abs(relative.Z) <= half.Z
end

--[=[
	Distance from `point` to `instance`. For a BasePart this is the distance to the nearest
	point of its box (0 when inside), so large objects are measured from their surface; for
	Models and Attachments it is the distance to their position. Nil for other instances.
]=]
function World.distanceTo(point: Vector3, instance: Instance): number?
	if instance:IsA("BasePart") then
		local relative = instance.CFrame:PointToObjectSpace(point)
		local half = instance.Size / 2
		local dx = math.max(math.abs(relative.X) - half.X, 0)
		local dy = math.max(math.abs(relative.Y) - half.Y, 0)
		local dz = math.max(math.abs(relative.Z) - half.Z, 0)
		return math.sqrt(dx * dx + dy * dy + dz * dz)
	end
	local position = World.positionOf(instance)
	if position == nil then
		return nil
	end
	return (position - point).Magnitude
end

--[=[
	The HumanoidRootPart of `player`'s character while it is alive, otherwise nil.
]=]
function World.rootPart(player: Player): BasePart?
	local character = player.Character
	if character == nil then
		return nil
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.Health <= 0 then
		return nil
	end
	local root = character:FindFirstChild("HumanoidRootPart")
	if root and root:IsA("BasePart") then
		return root
	end
	return nil
end

--[=[
	Moves `player`'s character to `target`:
	  - a BasePart: standing on its top surface (at a random spot on it when `spread` is true,
	    so a group moved together doesn't stack up), facing the part's front
	  - an Attachment: at its world position
	  - a CFrame: exactly there
	Returns false if the player has no character.
]=]
function World.placeCharacter(player: Player, target: Instance | CFrame, spread: boolean?): boolean
	local character = player.Character
	if character == nil then
		return false
	end
	local destination: CFrame
	if typeof(target) == "CFrame" then
		destination = target
	elseif typeof(target) == "Instance" and target:IsA("BasePart") then
		local size = target.Size
		local x, z = 0, 0
		if spread then
			x = (math.random() - 0.5) * math.max(size.X - 2, 0)
			z = (math.random() - 0.5) * math.max(size.Z - 2, 0)
		end
		destination = target.CFrame * CFrame.new(x, size.Y / 2 + STAND_HEIGHT, z)
	elseif typeof(target) == "Instance" and target:IsA("Attachment") then
		destination = target.WorldCFrame
	else
		error("[NovaCoop.World] placeCharacter target must be a BasePart, Attachment or CFrame", 2)
	end
	character:PivotTo(destination)
	return true
end

return World
