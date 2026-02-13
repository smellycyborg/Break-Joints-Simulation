local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local Packages = ReplicatedStorage:WaitForChild("CrockpotPackages")
local typed_remote = require(Packages:WaitForChild("typed-remote"))
local _Signal = require(Packages:WaitForChild("signal"))

-- Ragdoll effect constants
local DEFAULT_DEATH_TIME = 6
local BODY_VELOCITY_INITIAL_MAX_FORCE = Vector3.zero
local BODY_VELOCITY_INITIAL_VELOCITY = Vector3.zero
local BODY_VELOCITY_P = 25
local RAGDOLL_COLLISION_GROUP = "None"
local JOINTS_TO_PRESERVE = { HumanoidRootPart = true, Neck = true }
local BODY_VELOCITY_CHILD_NAME = "bodyVelocity"

-- Impulse effect constants (when joints break)
local IMPULSE_VEL_X_MIN = -2
local IMPULSE_VEL_X_MAX = 2
local IMPULSE_VEL_Y_MIN = 4
local IMPULSE_VEL_Y_MAX = 5
local IMPULSE_VEL_Z_MIN = -2
local IMPULSE_VEL_Z_MAX = 2
local IMPULSE_MAX_FORCE = Vector3.new(100, 1000, 100)
local IMPULSE_DURATION = 0.05
local IMPULSE_ZERO_MAX_FORCE = Vector3.zero
local IMPULSE_ZERO_P = 0
local IMPULSE_ZERO_VELOCITY = Vector3.zero

-- Ragdoll part physics
local RAGDOLL_PARTS_CAN_COLLIDE = true
local RAGDOLL_PARTS_MASSLESS = false

local Character = {}

-- State
local JointsBackup: { [Player]: { Root: CFrame, Joints: { [Motor6D]: any } } } = {}
local JointsBreaking: { [Player]: boolean } = {}
local PendingRestoreTasks: { [Player]: thread? } = {}

local _HealthPerPlayer: { [Player]: { [number]: number } } = {}

-- Debug system
local DEBUG_CHARACTER = false

local function debugLog(tag: string, ...)
	if DEBUG_CHARACTER then
		warn("[Character:" .. tag .. "]", ...)
	end
end

local function isValidRef(obj: Instance?): boolean
	return obj ~= nil and obj.Parent ~= nil
end

local function isPartValid(part: BasePart?): boolean
	return part ~= nil and part.Parent ~= nil and part:IsA("BasePart")
end

local function cleanupPlayerState(player: Player)
	JointsBackup[player] = nil
	JointsBreaking[player] = nil
	PendingRestoreTasks[player] = nil
	debugLog("Cleanup", "State cleared for", player.Name)
end

-- // Client Functions

function Character.ClientInit()
	local player: Player = Players.LocalPlayer

	Character.RestoreControls.OnClientEvent:Connect(function()
		local character = player.Character
		if not character or not character:IsDescendantOf(Workspace) then
			debugLog("RestoreControls", "No valid character")
			return
		end

		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid then
			debugLog("RestoreControls", "No humanoid found")
			return
		end

		local ok, err = pcall(function()
			humanoid:SetStateEnabled(Enum.HumanoidStateType.Freefall, true)
			humanoid.PlatformStand = false
		end)
		if not ok then
			warn("[Character:RestoreControls] Failed:", err)
		else
			debugLog("RestoreControls", "Controls restored")
		end
	end)
end

function Character.SimulateDeath(player: Player)
	local character = player.Character
	if not character or not character:IsDescendantOf(Workspace) then
		debugLog("SimulateDeath", "No valid character for", player.Name)
		return
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not humanoid then
		debugLog("SimulateDeath", "No humanoid for", player.Name)
		return
	end

	humanoid:SetStateEnabled(Enum.HumanoidStateType.Physics, true)
	humanoid.PlatformStand = true

	Character.BreakJointsForPlayer:FireServer()
end

-- // Server Functions

function Character.InitServer()
	-- Cleanup on character/player removal
	Players.PlayerRemoving:Connect(function(player: Player)
		cleanupPlayerState(player)
	end)

	local function setupPlayerCleanup(player: Player)
		player.CharacterRemoving:Connect(function()
			cleanupPlayerState(player)
		end)
		player.CharacterAdded:Connect(function()
			-- Clear stale state when new character spawns (avoids restoring wrong character)
			cleanupPlayerState(player)
		end)
	end

	for _, player in Players:GetPlayers() do
		setupPlayerCleanup(player)
	end
	Players.PlayerAdded:Connect(setupPlayerCleanup)

	Character.BreakJointsForPlayer.OnServerEvent:Connect(function(player: Player)
		if not player or not player.Parent then
			return
		end
		Character.BackUpJoints(player)
		Character.BreakJoints(player)
	end)

	RunService.PostSimulation:Connect(function()
		for player, _ in JointsBreaking do
			if player.Parent then
				Character.HandleCollide(player)
			else
				JointsBreaking[player] = nil
			end
		end
	end)
end

function Character.BackUpJoints(player: Player)
	if not player or not player.Parent then
		return
	end

	local character = player.Character
	if not character or not character:IsDescendantOf(Workspace) then
		debugLog("BackUpJoints", "No valid character for", player.Name)
		return
	end

	-- Don't overwrite existing backup (ragdoll already in progress)
	if JointsBackup[player] then
		debugLog("BackUpJoints", "Backup already exists for", player.Name)
		return
	end

	local rootPart = character:FindFirstChild("HumanoidRootPart")
	if not rootPart or not rootPart:IsA("BasePart") then
		debugLog("BackUpJoints", "No HumanoidRootPart for", player.Name)
		return
	end

	local backup: { Root: CFrame, Joints: { [Motor6D]: any } } = {
		Root = rootPart.CFrame,
		Joints = {},
	}

	for _, joint in character:GetDescendants() do
		if not joint:IsA("Motor6D") then
			continue
		end

		local part0 = joint.Part0
		local part1 = joint.Part1

		-- Skip if either part is missing/destroyed
		if not isPartValid(part0) then
			debugLog("BackUpJoints", "Motor6D", joint.Name, "has invalid Part0")
			continue
		end

		-- Part1 can be nil for some joints; store offset only if valid
		local part0Offset = part0.CFrame:ToObjectSpace(rootPart.CFrame)
		local part1Offset = nil
		if isPartValid(part1) then
			part1Offset = part1.CFrame:ToObjectSpace(rootPart.CFrame)
		end

		backup.Joints[joint] = {
			Joint = joint,
			Part0 = part0,
			Part1 = part1,
			C0 = joint.C0,
			C1 = joint.C1,
			Part0Offset = part0Offset,
			Part1Offset = part1Offset,
		}
	end

	JointsBackup[player] = backup
	local jointCount = 0
	for _ in backup.Joints do
		jointCount += 1
	end
	debugLog("BackUpJoints", "Backed up", jointCount, "joints for", player.Name)
end

function Character.BreakJoints(player: Player)
	if not player or not player.Parent then
		return
	end

	local character = player.Character
	if not character or not character:IsDescendantOf(Workspace) then
		debugLog("BreakJoints", "No valid character for", player.Name)
		cleanupPlayerState(player)
		return
	end

	local data = JointsBackup[player]
	if not data then
		debugLog("BreakJoints", "No backup data, creating backup for", player.Name)
		Character.BackUpJoints(player)
		data = JointsBackup[player]
		if not data then
			return
		end
	end

	JointsBreaking[player] = true

	-- Apply physics to all BaseParts (R6 and R15)
	for _, part in character:GetDescendants() do
		if not part:IsA("BasePart") then
			continue
		end
		if not isPartValid(part) then
			continue
		end

		part.CanCollide = RAGDOLL_PARTS_CAN_COLLIDE
		part.CollisionGroup = RAGDOLL_COLLISION_GROUP
		part.Massless = RAGDOLL_PARTS_MASSLESS
		part:SetNetworkOwner(nil)

		local bodyVelocity = part:FindFirstChild(BODY_VELOCITY_CHILD_NAME)
		if not bodyVelocity or not bodyVelocity:IsA("BodyVelocity") then
			bodyVelocity = Instance.new("BodyVelocity")
			bodyVelocity.Name = BODY_VELOCITY_CHILD_NAME
			bodyVelocity.MaxForce = BODY_VELOCITY_INITIAL_MAX_FORCE
			bodyVelocity.Velocity = BODY_VELOCITY_INITIAL_VELOCITY
			bodyVelocity.P = BODY_VELOCITY_P
			bodyVelocity.Parent = part
		end
	end

	-- Break joints (detach Part1)
	for joint, info in pairs(data.Joints) do
		if not isValidRef(joint) then
			continue
		end
		if JOINTS_TO_PRESERVE[joint.Name] then
			continue
		end

		joint.Part1 = nil

		for _, part in { info.Part0, info.Part1 } do
			if isPartValid(part) then
				part.CanCollide = RAGDOLL_PARTS_CAN_COLLIDE
				part.Anchored = false
				Character.ApplyImpulseToPart(part)
			end
		end
	end

	-- Schedule restore with cleanup awareness
	local restoreThread = task.delay(DEFAULT_DEATH_TIME, function()
		PendingRestoreTasks[player] = nil
		Character.RestoreJoints(player)
	end)
	PendingRestoreTasks[player] = restoreThread

	debugLog("BreakJoints", "Joints broken for", player.Name)
end

function Character.RestoreJoints(player: Player)
	if not player or not player.Parent then
		cleanupPlayerState(player)
		return
	end

	local character = player.Character
	if not character or not character:IsDescendantOf(Workspace) then
		debugLog("RestoreJoints", "No valid character, skipping restore for", player.Name)
		cleanupPlayerState(player)
		return
	end

	local data = JointsBackup[player]
	if not data then
		debugLog("RestoreJoints", "No backup data for", player.Name)
		JointsBreaking[player] = nil
		return
	end

	JointsBreaking[player] = nil

	local rootPart = character:FindFirstChild("HumanoidRootPart")
	if not rootPart or not rootPart:IsA("BasePart") then
		debugLog("RestoreJoints", "No HumanoidRootPart, cannot restore for", player.Name)
		cleanupPlayerState(player)
		return
	end

	-- Restore root position
	rootPart.CFrame = data.Root

	-- Restore each joint (skip destroyed parts/joints)
	for joint, info in pairs(data.Joints) do
		if not isValidRef(joint) then
			continue
		end

		local part0 = info.Part0
		local part1 = info.Part1

		-- Anchor parts before repositioning
		if isPartValid(part0) then
			part0.Anchored = true
		end
		if isPartValid(part1) then
			part1.Anchored = true
		end

		-- Reposition parts
		if isPartValid(part0) and info.Part0Offset then
			part0.CFrame = rootPart.CFrame * info.Part0Offset
		end
		if isPartValid(part1) and info.Part1Offset then
			part1.CFrame = rootPart.CFrame * info.Part1Offset
		end

		-- Reattach joint only if both parts still exist
		if isPartValid(part0) then
			joint.Part0 = part0
			joint.C0 = info.C0
			if isPartValid(part1) then
				joint.Part1 = part1
				joint.C1 = info.C1
			else
				joint.Part1 = nil
			end
		end

		-- Unanchor
		if isPartValid(part0) then
			part0.Anchored = false
		end
		if isPartValid(part1) then
			part1.Anchored = false
		end
	end

	-- Remove bodyVelocity from parts to prevent drift
	for _, part in character:GetDescendants() do
		if part:IsA("BasePart") then
			local bv = part:FindFirstChild(BODY_VELOCITY_CHILD_NAME)
			if bv then
				bv:Destroy()
			end
		end
	end

	-- Clear backup after successful restore
	JointsBackup[player] = nil

	Character.RestoreControls:FireClient(player)
	debugLog("RestoreJoints", "Restored for", player.Name)
end

function Character.HandleCollide(player: Player)
	if not player or not player.Parent then
		return
	end

	local character = player.Character
	if not character or not character:IsDescendantOf(Workspace) then
		return
	end

	if not JointsBreaking[player] then
		return
	end

	-- Use GetDescendants to handle R15 nested structure
	for _, part in character:GetDescendants() do
		if part:IsA("BasePart") and isPartValid(part) then
			part.CanCollide = RAGDOLL_PARTS_CAN_COLLIDE
		end
	end
end

function Character.ApplyImpulseToPart(part: BasePart?)
	if not isPartValid(part) then
		debugLog("ApplyImpulse", "Invalid part")
		return
	end

	local safePart = part :: BasePart
	local bodyVelocity = safePart:FindFirstChild(BODY_VELOCITY_CHILD_NAME)
	if not bodyVelocity or not bodyVelocity:IsA("BodyVelocity") then
		debugLog("ApplyImpulse", "No bodyVelocity on", safePart.Name)
		return
	end

	bodyVelocity.Velocity = Vector3.new(
		math.random(IMPULSE_VEL_X_MIN, IMPULSE_VEL_X_MAX),
		math.random(IMPULSE_VEL_Y_MIN, IMPULSE_VEL_Y_MAX),
		math.random(IMPULSE_VEL_Z_MIN, IMPULSE_VEL_Z_MAX)
	)
	bodyVelocity.MaxForce = IMPULSE_MAX_FORCE
	bodyVelocity.P = BODY_VELOCITY_P

	task.delay(IMPULSE_DURATION, function()
		if not isPartValid(safePart) then
			return
		end
		local bv = safePart:FindFirstChild(BODY_VELOCITY_CHILD_NAME)
		if bv and bv:IsA("BodyVelocity") then
			bv.MaxForce = IMPULSE_ZERO_MAX_FORCE
			bv.P = IMPULSE_ZERO_P
			bv.Velocity = IMPULSE_ZERO_VELOCITY
		end
	end)
end

-- Debug: Expose for external toggling
function Character.SetDebug(enabled: boolean)
	DEBUG_CHARACTER = enabled
end

function Character.GetDebug(): boolean
	return DEBUG_CHARACTER
end

-- // Remotes
Character.RestoreControls = typed_remote.event("RestoreControls", ReplicatedStorage)
Character.BreakJointsForPlayer = typed_remote.event("BreakJointsForPlayer", ReplicatedStorage)

return Character
