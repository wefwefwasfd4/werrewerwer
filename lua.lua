local OUTFITY_CAC_CONFIG = {queueToken = "c58a3ef22efa28e4186c8b5b52bdbd3d658f514b3785a54bdcdff127f7f4f55d"}
-- VPS transport for the supplied v5 worker. Private configuration is prepended at packaging time.
local Players = game:GetServbuice("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local StarterGui = game:GetService("StarterGui")
local SoundService = game:GetService("SoundService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local Player = Players.LocalPlayer
local playerDeadline = os.clock() + 30
while not Player and os.clock() < playerDeadline do
	task.wait(0.1)
	Player = Players.LocalPlayer
end
assert(Player, "Run this worker in its existing Roblox client environment, not a server Script")
local config = assert(OUTFITY_CAC_CONFIG, "Use the configured VPS worker copy")
local POLL_INTERVAL = 0.4
local SHOW_LOG_GUI = config.showLogGui ~= false
local FPS_CAP = 30
local DISABLE_AUDIO = true
local MAX_LOG_LINES = 30
local WORKER_VERSION = "vps-v5-direct"
local HTTP_MAX_ATTEMPTS = 3
local HTTP_RETRY_BASE = 0.12
local HTTP_TIMEOUT = 8
local MAX_SAFE_INTEGER = 9007199254740991
local AUTH_FAILURE_DELAY = 5
local OUTFIT_BUSY_RETRY_DELAYS = { 2, 4, 8 }
-- Conservative client pacing, not a claim about the game's undocumented quota.
local LOOKUP_MIN_INTERVAL = 1
local LOOKUP_MAX_INTERVAL = 4

local PlayerGui = SHOW_LOG_GUI and Player:WaitForChild("PlayerGui", 8) or nil
local CommunityRemote
local clientId = nil
local clientIdRequested = false
local busyStreak = 0
local lookupInterval = LOOKUP_MIN_INTERVAL
local nextLookupAt = 0
local successfulLookups = 0
local active = true
local MY_USER_ID = tostring(Player.UserId)
local WORKER_INSTANCE_ID = MY_USER_ID .. ":" .. HttpService:GenerateGUID(false)

local requestImpl = (syn and syn.request) or (http and http.request) or request
local log

local function responseOk(response)
	local status = tonumber(response and response.StatusCode) or 0
	return status >= 200 and status < 300
end

local function roundNumber(value, decimals)
	if typeof(value) ~= "number" or value ~= value then
		return 0
	end

	local factor = 10 ^ (decimals or 3)
	return math.floor(value * factor + 0.5) / factor
end

local function optimizeGraphics()
	local fpsCapApplied = false
	if typeof(setfpscap) == "function" then
		fpsCapApplied = pcall(setfpscap, FPS_CAP)
	end

	pcall(function()
		settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
	end)
	local renderingDisabled = pcall(function()
		RunService:Set3dRenderingEnabled(false)
	end)

	if not renderingDisabled then
		Lighting.GlobalShadows = false
		Lighting.Brightness = 1
		Lighting.Ambient = Color3.new(1, 1, 1)
		Lighting.OutdoorAmbient = Color3.new(1, 1, 1)
		Lighting.EnvironmentDiffuseScale = 0
		Lighting.EnvironmentSpecularScale = 0
		Lighting.Technology = Enum.Technology.Compatibility

		for _, effect in ipairs(Lighting:GetChildren()) do
			if effect:IsA("PostEffect") then
				effect.Enabled = false
			end
		end

		local terrain = Workspace:FindFirstChildOfClass("Terrain")
		if terrain then
			terrain.WaterReflectance = 0
			terrain.WaterTransparency = 1
			terrain.WaterWaveSize = 0
			terrain.WaterWaveSpeed = 0
		end

		for _, obj in ipairs(Workspace:GetDescendants()) do
			if obj:IsA("Texture") or obj:IsA("Decal") then
				obj.Texture = ""
			elseif obj:IsA("ParticleEmitter") or obj:IsA("Trail") then
				obj.Enabled = false
			end
		end
	end

	pcall(function()
		StarterGui:SetCoreGuiEnabled(Enum.CoreGuiType.All, false)
	end)
	pcall(function()
		StarterGui:SetCore("ChatActive", false)
	end)

	pcall(function()
		UserInputService.MouseIconEnabled = false
	end)

	if DISABLE_AUDIO then
		pcall(function()
			UserSettings():GetService("UserGameSettings").MasterVolume = 0
		end)
		pcall(function()
			SoundService.AmbientReverb = Enum.ReverbType.NoReverb
			SoundService.DopplerScale = 0
		end)
		for _, sound in ipairs(SoundService:GetDescendants()) do
			if sound:IsA("Sound") then
				sound:Stop()
				sound.Volume = 0
			end
		end
	end

	local fpsStatus = fpsCapApplied and (tostring(FPS_CAP) .. " FPS") or "FPS cap unsupported"
	log("Headless optimizations enabled - " .. fpsStatus)
end

local function createCleanLogger()
	if not SHOW_LOG_GUI or not PlayerGui then
		return function(message)
			print("[CAC] " .. message)
		end
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "CACLogger"
	gui.ResetOnSpawn = false
	gui.Parent = PlayerGui

	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromOffset(540, 320)
	frame.Position = UDim2.fromOffset(16, 16)
	frame.BackgroundColor3 = Color3.fromRGB(17, 17, 23)
	frame.BorderSizePixel = 0
	frame.Parent = gui

	local logBox = Instance.new("TextLabel")
	logBox.Size = UDim2.fromScale(1, 1)
	logBox.BackgroundTransparency = 1
	logBox.TextColor3 = Color3.new(1, 1, 1)
	logBox.Font = Enum.Font.Code
	logBox.TextSize = 13.5
	logBox.TextXAlignment = Enum.TextXAlignment.Left
	logBox.TextYAlignment = Enum.TextYAlignment.Top
	logBox.TextWrapped = false
	logBox.Text = "[CAC] Logger started - " .. os.date("%H:%M:%S") .. " - Worker " .. MY_USER_ID
	logBox.Parent = frame

	local function addLine(message)
		print("[CAC] " .. message)
		if not logBox.Parent then
			return
		end

		logBox.Text = logBox.Text .. "\n" .. message
		local lines = string.split(logBox.Text, "\n")
		if #lines > MAX_LOG_LINES then
			logBox.Text = table.concat(lines, "\n", #lines - MAX_LOG_LINES + 1)
		end
	end

	local stopButton = Instance.new("TextButton")
	stopButton.Size = UDim2.fromOffset(86, 26)
	stopButton.Position = UDim2.new(1, -94, 0, 6)
	stopButton.BackgroundColor3 = Color3.fromRGB(210, 60, 60)
	stopButton.TextColor3 = Color3.new(1, 1, 1)
	stopButton.Font = Enum.Font.Code
	stopButton.TextSize = 13
	stopButton.Text = "STOP"
	stopButton.Parent = frame
	stopButton.MouseButton1Click:Connect(function()
		active = false
		gui:Destroy()
		warn("[CAC] Listener manually terminated")
	end)

	return addLine
end

log = createCleanLogger()
log("Starting CAC worker " .. WORKER_VERSION .. " - " .. WORKER_INSTANCE_ID)

local function initializeWorker()
	if typeof(config.queueToken) ~= "string" or #config.queueToken < 32 then
		log("Missing VPS worker token")
		return false
	end
	log("Waiting for CAC game remotes")
	local events = ReplicatedStorage:WaitForChild("Events", 30)
	if not active then return false end
	CommunityRemote = events and events:WaitForChild("CommunityOutfitsRemote", 30)
	if not active then return false end
	if not CommunityRemote then
		log("Startup stopped: CAC remotes were not found. Join the CAC game before starting this script.")
		return false
	end
	return true
end

local function performRequest(options)
	if typeof(requestImpl) == "function" then
		return requestImpl(options)
	end

	local nativeOptions = table.clone(options)
	nativeOptions.Timeout = nil -- Executor-specific; not a RequestAsync field.
	return HttpService:RequestAsync(nativeOptions)
end

local function performJsonRequest(method, url, body, extraHeaders, maxAttempts)
	local headers = {
		["Content-Type"] = "application/json",
	}
	for key, value in pairs(extraHeaders or {}) do
		headers[key] = value
	end

	local attempts = maxAttempts or HTTP_MAX_ATTEMPTS
	local encodedBody = typeof(body) == "string" and body or (body and HttpService:JSONEncode(body) or nil)
	local lastResponse = nil
	for attempt = 1, attempts do
		local success, response = pcall(function()
			return performRequest({
				Url = url,
				Method = method,
				Headers = headers,
				Body = encodedBody,
				Timeout = HTTP_TIMEOUT,
			})
		end)

		if success and response then
			lastResponse = response
			local status = tonumber(response.StatusCode) or 0
			if status >= 200 and status < 300 then
				local ok, decoded = pcall(function()
					return HttpService:JSONDecode(response.Body)
				end)
				return ok and decoded or nil, response
			end

			if status ~= 408 and status ~= 429 and status < 500 then
				break
			end
		end

		if attempt < attempts then
			task.wait(HTTP_RETRY_BASE * 2 ^ (attempt - 1) + math.random() * 0.05)
		end
	end

	return nil, lastResponse
end

local function getAccessoryTypeName(accessoryType)
	if typeof(accessoryType) == "EnumItem" then
		return accessoryType.Name
	end

	return tostring(accessoryType or "Hat")
end

local function serializeAccessories(description)
	local ok, accessories = pcall(function()
		return description:GetAccessories(true)
	end)
	if not ok or typeof(accessories) ~= "table" then
		return {}
	end

	local result = {}
	for _, accessory in ipairs(accessories) do
		local entry = {
			assetId = tonumber(accessory.AssetId) or 0,
			type = getAccessoryTypeName(accessory.AccessoryType),
			isLayered = accessory.IsLayered == true,
		}

		if accessory.Order ~= nil then
			entry.order = tonumber(accessory.Order) or accessory.Order
		end
		if accessory.Puffiness ~= nil then
			entry.puffiness = roundNumber(tonumber(accessory.Puffiness) or 0, 3)
		end

		table.insert(result, entry)
	end

	table.sort(result, function(a, b)
		if a.type ~= b.type then
			return a.type < b.type
		end
		if (a.order or 0) ~= (b.order or 0) then
			return (a.order or 0) < (b.order or 0)
		end
		return (a.assetId or 0) < (b.assetId or 0)
	end)

	return result
end

local ANIMATION_PROPERTIES = {
	{ key = "walk", property = "WalkAnimation" },
	{ key = "run", property = "RunAnimation" },
	{ key = "jump", property = "JumpAnimation" },
	{ key = "idle", property = "IdleAnimation" },
	{ key = "fall", property = "FallAnimation" },
	{ key = "swim", property = "SwimAnimation" },
	{ key = "climb", property = "ClimbAnimation" },
	{ key = "mood", property = "MoodAnimation" },
}

local function serializeAnimations(description)
	local animations = {}

	for _, animation in ipairs(ANIMATION_PROPERTIES) do
		animations[animation.key] = tonumber(description[animation.property]) or 0
	end
	return animations
end

local function descriptionToResult(humanoid, description)
	if not humanoid or not description then
		return { error = "Failed to read outfit" }
	end

	local accessories = serializeAccessories(description)
	local animations = serializeAnimations(description)

	return {
		RigType = humanoid.RigType.Name,
		Colors = {
			Head = description.HeadColor:ToHex(),
			Torso = description.TorsoColor:ToHex(),
			LeftArm = description.LeftArmColor:ToHex(),
			RightArm = description.RightArmColor:ToHex(),
			LeftLeg = description.LeftLegColor:ToHex(),
			RightLeg = description.RightLegColor:ToHex(),
		},
		Clothing = {
			Shirt = description.Shirt or 0,
			Pants = description.Pants or 0,
			TShirt = description.GraphicTShirt or 0,
		},
		Accessories = {
			Other = accessories,
		},
		Scales = {
			Height = roundNumber(description.HeightScale or 0, 4),
			Width = roundNumber(description.WidthScale or 0, 4),
			Head = roundNumber(description.HeadScale or 0, 4),
			Depth = roundNumber(description.DepthScale or 0, 4),
			Proportion = roundNumber(description.ProportionScale or 0, 4),
			BodyType = roundNumber(description.BodyTypeScale or 0, 4),
		},
		Body = {
			Head = description.Head or 0,
			Torso = description.Torso or 0,
			LeftArm = description.LeftArm or 0,
			RightArm = description.RightArm or 0,
			LeftLeg = description.LeftLeg or 0,
			RightLeg = description.RightLeg or 0,
			Face = description.Face or 0,
		},
		Animations = animations,
	}
end

-- Data-only adapter for the ordered Items array observed in CAC's client
-- serialization code. No character changes, game-module requires or asset loads.
local OUTFIT_PROPERTIES = {
	"BackAccessory", "FaceAccessory", "FrontAccessory", "HairAccessory",
	"HatAccessory", "NeckAccessory", "ShouldersAccessory", "WaistAccessory",
	"ClimbAnimation", "FallAnimation", "IdleAnimation", "JumpAnimation",
	"RunAnimation", "SwimAnimation", "WalkAnimation",
	"HeadColor", "LeftArmColor", "LeftLegColor", "RightArmColor", "RightLegColor", "TorsoColor",
	"Face", "Head", "LeftArm", "LeftLeg", "RightArm", "RightLeg", "Torso",
	"GraphicTShirt", "Pants", "Shirt", "BodyTypeScale", "DepthScale", "HeadScale",
	"HeightScale", "ProportionScale", "WidthScale", "LayeredClothing", "MoodAnimation",
}
local RIGID_TYPES = { "Back", "Face", "Front", "Hair", "Hat", "Neck", "Shoulder", "Waist" }

local function finiteNonnegative(value)
	local number = tonumber(value)
	return number and number == number and number >= 0 and number <= MAX_SAFE_INTEGER and number or nil
end

local function outfitInfoToResult(info)
	if typeof(info) ~= "table" or typeof(info.Items) ~= "table" then
		return nil, "Unrecognized outfit payload"
	end
	local rig = info.RigType or "R15"
	if rig ~= "R6" and rig ~= "R15" then return nil, "Unrecognized outfit rig" end
	local description, accessories = {}, {}
	for index, property in ipairs(OUTFIT_PROPERTIES) do
		local value = info.Items[index]
		if index <= #RIGID_TYPES then
			if typeof(value) ~= "string" then return nil, "Unrecognized accessory list" end
			for asset in value:gmatch("[^,]+") do
				local id = finiteNonnegative(asset)
				if not id or id % 1 ~= 0 then return nil, "Invalid accessory ID" end
				if id > 0 then
					accessories[#accessories + 1] = { AssetId = id, AccessoryType = RIGID_TYPES[index], IsLayered = false }
				end
			end
		elseif property:match("Color$") then
			if typeof(value) ~= "string" then return nil, "Unrecognized body colour" end
			local r, g, b = value:match("^%s*(%d+)%s*,%s*(%d+)%s*,%s*(%d+)%s*$")
			r, g, b = tonumber(r), tonumber(g), tonumber(b)
			if not r or not g or not b or math.max(r, g, b) > 255 then return nil, "Invalid body colour" end
			description[property] = Color3.fromRGB(r, g, b)
		elseif property == "LayeredClothing" then
			if value ~= nil and typeof(value) ~= "table" then return nil, "Unrecognized layered clothing" end
			for _, item in ipairs(value or {}) do
				if typeof(item) ~= "table" then return nil, "Invalid layered clothing" end
				local id = finiteNonnegative(item.AssetId)
				if not id or id % 1 ~= 0 or typeof(item.AccessoryType) ~= "string" then
					return nil, "Invalid layered accessory"
				end
				accessories[#accessories + 1] = {
					AssetId = id, AccessoryType = item.AccessoryType, IsLayered = true,
					Order = item.Order, Puffiness = item.Puffiness,
				}
			end
		else
			-- MoodAnimation is optional in older payloads. Core fields must be
			-- present so a shifted/new schema cannot silently produce wrong JSON.
			if property == "MoodAnimation" and value == nil then value = 0 end
			local number = finiteNonnegative(value)
			if not number or (not property:match("Scale$") and number % 1 ~= 0) then
				return nil, "Unrecognized outfit property layout"
			end
			description[property] = number
		end
	end
	function description:GetAccessories() return accessories end
	return descriptionToResult({ RigType = { Name = rig } }, description)
end

local function waitForLookupSlot(expiresAt)
	local delay = math.max(0, nextLookupAt - os.clock())
	if not active then return false, "Import stopped" end
	if expiresAt and expiresAt <= DateTime.now().UnixTimestampMillis + delay * 1000 then
		return false, "This import expired. Please try again."
	end
	if delay > 0 then task.wait(delay) end
	if not active then return false, "Import stopped" end
	if expiresAt and expiresAt <= DateTime.now().UnixTimestampMillis then
		return false, "This import expired. Please try again."
	end
	nextLookupAt = os.clock() + lookupInterval
	return true
end

local function lookupCooledDown()
	successfulLookups = 0
	lookupInterval = math.min(LOOKUP_MAX_INTERVAL, lookupInterval + 0.5)
	nextLookupAt = math.max(nextLookupAt, os.clock() + lookupInterval)
	log(string.format("CAC cooldown; lookup spacing now %.2fs", lookupInterval))
end

local function lookupSucceeded()
	successfulLookups += 1
	if successfulLookups >= 10 then
		successfulLookups = 0
		lookupInterval = math.max(LOOKUP_MIN_INTERVAL, lookupInterval - 0.25)
	end
end

local function lookupOutfitOnce(code, expiresAt)
	if not clientIdRequested then
		local ready, failure = waitForLookupSlot(expiresAt)
		if not ready then return nil, failure end
		local ok, value = pcall(function()
			return CommunityRemote:InvokeServer({ Action = "GetClientId" })
		end)
		if ok and value == "OnCooldown" then
			lookupCooledDown()
			return nil, "rate_limited"
		end
		-- The inspected client forwards this opaque value unchanged; it can
		-- be a table, not just a string/number. Do not invent or unwrap tokens.
		clientIdRequested = true
		if ok and value ~= nil and value ~= false then
			clientId = value
		else
			-- The original working worker omitted ClientId. Let the existing
			-- server decide whether that legacy request is supported.
			log("Client ID unavailable; trying the original outfit lookup")
		end
	end
	local ready, failure = waitForLookupSlot(expiresAt)
	if not ready then return nil, failure end
	local ok, info = pcall(function()
		return CommunityRemote:InvokeServer({ Action = "GetFromOutfitCode", OutfitCode = code, ClientId = clientId })
	end)
	if not ok then
		if clientId == nil then clientIdRequested = false end
		return nil, "lookup_unavailable"
	end
	if info == "OnCooldown" then
		lookupCooledDown()
		return nil, "rate_limited"
	end
	lookupSucceeded()
	if typeof(info) ~= "table" then
		if clientId == nil then clientIdRequested = false end
		return nil, "Outfit code was not found"
	end
	if info.Hidden or info.Banned then return nil, "This outfit is unavailable" end
	return info
end

local function fetchOutfitInfo(code, expiresAt, deferWhenBusy)
	for attempt = 1, #OUTFIT_BUSY_RETRY_DELAYS + 1 do
		if not active then return nil, "Import stopped" end
		if expiresAt and expiresAt <= DateTime.now().UnixTimestampMillis then
			return nil, "This import expired. Please try again."
		end
		local info, failure = lookupOutfitOnce(code, expiresAt)
		if info or (failure ~= "rate_limited" and failure ~= "lookup_unavailable") then return info, failure end
		-- Pool jobs release their claim instead of tying up a throttled worker.
		if deferWhenBusy then
			return nil, failure == "rate_limited" and "The outfit service is busy. Please try again shortly."
				or "The outfit service could not be reached. Please try again shortly.", true
		end
		local delay = OUTFIT_BUSY_RETRY_DELAYS[attempt]
		if not delay then break end
		if expiresAt and expiresAt <= DateTime.now().UnixTimestampMillis + delay * 1000 then
			return nil, "This import expired. Please try again."
		end
		log("Outfit service temporarily busy; retrying in " .. tostring(delay) .. "s")
		task.wait(delay)
	end
	return nil, "The outfit service is busy. Please try again shortly.", true
end

local function processSingleOutfit(hexCode, requesterName, expiresAt, deferWhenBusy)
	if typeof(hexCode) ~= "string" or not hexCode:match("^[%da-fA-F]+$") then
		return { error = "Invalid outfit code" }
	end
	local code = tonumber(hexCode, 16)
	if not code or code > MAX_SAFE_INTEGER or code % 1 ~= 0 then
		return { error = "Outfit code is outside the supported numeric range" }
	end

	log("Processing - " .. requesterName .. " - code " .. tostring(code))
	local fetchStarted = os.clock()
	local outfitInfo, fetchError, retryable = fetchOutfitInfo(code, expiresAt, deferWhenBusy)
	if not outfitInfo then return { error = fetchError, retryable = retryable or nil } end
	local converted, direct, conversionError = pcall(outfitInfoToResult, outfitInfo)
	if converted and direct then
		log(string.format("Outfit read directly in %.2fs; no avatar change", os.clock() - fetchStarted))
		return direct
	end
	log("Cannot verify this outfit: " .. tostring(converted and conversionError or "conversion unavailable"))
	return { error = "This outfit could not be verified from its code." }
end

local function queuePost(body, attempts)
	return performJsonRequest("POST", "https://outfity.lol/api/cac/agent", body,
		{ Authorization = "Bearer " .. config.queueToken }, attempts)
end

local function pollOnce()
	-- A lost claim response is recovered by the server lease, never by guessing a job ID.
	local reply, response = queuePost({action = "claim"}, 1)
	if not responseOk(response) or typeof(reply) ~= "table" then
		log("Queue unavailable (HTTP " .. tostring(response and response.StatusCode or "network error") .. ")")
		return AUTH_FAILURE_DELAY
	end
	local job = reply.job
	if typeof(job) ~= "table" then return POLL_INTERVAL end
	local ok, result = pcall(processSingleOutfit, job.code, job.requestId, job.expiresAt, true)
	if not ok then result = {error = "Failed to read this outfit"} end
	local _, saved = queuePost({
		action = "finish", requestId = job.requestId, position = job.position,
		code = job.code, lease = job.lease, result = result,
	}, HTTP_MAX_ATTEMPTS)
	log(responseOk(saved) and ("Saved " .. job.code) or ("Save unconfirmed for " .. job.code))
	if result.retryable then
		busyStreak = math.min(busyStreak + 1, #OUTFIT_BUSY_RETRY_DELAYS)
		return OUTFIT_BUSY_RETRY_DELAYS[busyStreak]
	end
	busyStreak = 0
	return responseOk(saved) and 0 or AUTH_FAILURE_DELAY
end

if not initializeWorker() then return end
task.spawn(function() pcall(optimizeGraphics) end)
local idleConnection = Player.Idled:Connect(function()
	if active then pcall(function()
		VirtualUser:CaptureController()
		VirtualUser:ClickButton2(Vector2.new())
	end) end
end)
task.spawn(function()
	log("VPS queue ready")
	while active do
		local ok, delay = pcall(pollOnce)
		if not ok then log("Queue request interrupted") end
		task.wait(ok and delay or AUTH_FAILURE_DELAY)
	end
	idleConnection:Disconnect()
end)
