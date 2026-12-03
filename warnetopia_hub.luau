-- d:\Users\MODERN 14\Documents\GEMINI\warnetopia_hub.luau
-- Warnetopia Hub (Rayfield Gen2) — Smart Progression, Auto Farm, Auto Buy, Town Life & ESP

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local VirtualUser = game:GetService("VirtualUser")

local LocalPlayer = Players.LocalPlayer
local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local ActionRemote = Remotes:WaitForChild("Action")
local SnapshotRemote = Remotes:WaitForChild("Snapshot")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local GameConfig = require(Shared:WaitForChild("GameConfig"))
local Layout = require(Shared:WaitForChild("Layout"))
local PlaceLogic = require(Shared:WaitForChild("PlaceLogic"))
local Util = require(Shared:WaitForChild("Util"))

local DataFolder = Shared:WaitForChild("Data")
local Catalog = require(DataFolder:WaitForChild("Catalog"))
local Content = require(DataFolder:WaitForChild("Content"))
local LifeData = require(DataFolder:WaitForChild("Life"))
local LifeSpots = require(DataFolder:WaitForChild("LifeSpots"))
local Stores = require(DataFolder:WaitForChild("Stores"))

local S = Config.S or 3.5

-- Reload / cleanup support (works both in Real live-reload and standalone execution)
local genv = (getgenv and getgenv()) or _G
if type(genv.__WarnetopiaHubCleanup) == "function" then
    pcall(genv.__WarnetopiaHubCleanup)
    genv.__WarnetopiaHubCleanup = nil
end

local _STATE = rawget(getfenv and getfenv() or _G, "STATE")
local conns = {}
local cleanups = {}
local running = true

local function trackConn(sig, fn)
    if _STATE and _STATE.connect then
        return _STATE.connect(sig, fn)
    end
    local c = sig:Connect(fn)
    table.insert(conns, c)
    return c
end

local function onCleanup(fn)
    if _STATE and _STATE.onCleanup then
        _STATE.onCleanup(fn)
    end
    table.insert(cleanups, fn)
end

local function isAlive()
    if not running then
        return false
    end
    if _STATE and _STATE.alive then
        return _STATE.alive()
    end
    return true
end

local function fullCleanup()
    running = false
    for _, c in ipairs(conns) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(conns)
    for _, fn in ipairs(cleanups) do
        pcall(fn)
    end
    table.clear(cleanups)
end

genv.__WarnetopiaHubCleanup = fullCleanup
if _STATE and _STATE.onCleanup then
    _STATE.onCleanup(function()
        running = false
        for _, fn in ipairs(cleanups) do
            pcall(fn)
        end
        table.clear(cleanups)
    end)
end

-- Locate live Windows controller & hook Snapshot
local windowsRef = nil
local cachedSnap = nil

local function findWindowsRef()
    if windowsRef and windowsRef.snap then
        return windowsRef
    end
    if getconnections then
        for _, c in ipairs(getconnections(SnapshotRemote.OnClientEvent)) do
            if c.Function and debug and debug.getupvalues then
                local ok, uvs = pcall(debug.getupvalues, c.Function)
                if ok and type(uvs) == "table" then
                    for _, uv in pairs(uvs) do
                        if type(uv) == "table" and rawget(uv, "snap") ~= nil then
                            windowsRef = uv
                            return uv
                        end
                    end
                end
            end
        end
    end
    return nil
end

trackConn(SnapshotRemote.OnClientEvent, function(snap)
    cachedSnap = snap
end)

local function getSnap()
    local w = findWindowsRef()
    if w and w.snap then
        return w.snap
    end
    return cachedSnap
end

local function sendAction(name, payload)
    ActionRemote:FireServer(name, payload or {})
end

local function getLotId()
    return LocalPlayer:GetAttribute("LotId")
end

local function getLotModel()
    local lotId = getLotId()
    local map = workspace:FindFirstChild("Map")
    local lots = map and map:FindFirstChild("Lots")
    return lotId and lots and lots:FindFirstChild("Lot" .. tostring(lotId)) or nil
end

local function getCharacterParts()
    local char = LocalPlayer.Character
    if not char then return nil, nil, nil end
    local hrp = char:FindFirstChild("HumanoidRootPart")
    local hum = char:FindFirstChildOfClass("Humanoid")
    return char, hrp, hum
end

-- Movement helper respecting GameConfig.MOVE_GUARD (max continuous ~16.38 studs/s)
local movingLock = false
local function safeWalkTo(targetPos, stopDist, timeoutSec)
    stopDist = stopDist or 6
    timeoutSec = timeoutSec or 25
    local _, hrp, hum = getCharacterParts()
    if not hrp or not hum then return false end
    if (hrp.Position - targetPos).Magnitude <= stopDist then
        return true
    end
    if movingLock then return false end
    movingLock = true

    local ok = false
    local started = os.clock()
    local speed = math.min(15.8, (GameConfig.PLAYER_SPEED or 3.6) * S * ((GameConfig.MOVE_GUARD and GameConfig.MOVE_GUARD.margin or 1.3) - 0.04))

    local stepConn
    stepConn = RunService.Heartbeat:Connect(function(dt)
        if not isAlive() or os.clock() - started > timeoutSec then
            stepConn:Disconnect()
            movingLock = false
            return
        end
        local _, curHrp, curHum = getCharacterParts()
        if not curHrp or not curHum or curHum.Health <= 0 then
            stepConn:Disconnect()
            movingLock = false
            return
        end
        local delta = Vector3.new(targetPos.X - curHrp.Position.X, 0, targetPos.Z - curHrp.Position.Z)
        local dist = delta.Magnitude
        local yDiff = math.abs(targetPos.Y - curHrp.Position.Y)
        if dist <= stopDist and yDiff <= 8 then
            ok = true
            stepConn:Disconnect()
            movingLock = false
            return
        end
        local step = math.min(dist, speed * dt)
        local dir = dist > 0.01 and delta.Unit or Vector3.zero
        local nextX = curHrp.Position.X + dir.X * step
        local nextZ = curHrp.Position.Z + dir.Z * step
        local nextY = curHrp.Position.Y
        if dist < 6 and yDiff > 2 then
            nextY = targetPos.Y + 3
        end
        curHrp.AssemblyLinearVelocity = Vector3.zero
        curHrp.CFrame = CFrame.lookAt(Vector3.new(nextX, nextY, nextZ), Vector3.new(targetPos.X, nextY, targetPos.Z))
    end)

    while movingLock and isAlive() do
        task.wait(0.05)
    end
    if stepConn and stepConn.Connected then
        stepConn:Disconnect()
    end
    movingLock = false
    return ok
end

local function triggerPrompt(prompt, walkIfFar)
    if not prompt or not prompt.Parent then return false end
    local pos
    if prompt.Parent:IsA("BasePart") then
        pos = prompt.Parent.Position
    elseif prompt.Parent:IsA("Model") then
        pos = prompt.Parent:GetPivot().Position
    elseif prompt.Parent:IsA("Attachment") then
        pos = prompt.Parent.WorldPosition
    end
    local _, hrp = getCharacterParts()
    if pos and hrp then
        local dist = (hrp.Position - pos).Magnitude
        if dist > 14 then
            if not walkIfFar then
                return false
            end
            if not safeWalkTo(pos, 7, 25) then
                return false
            end
            task.wait(0.1)
        end
    end
    local oldHold = prompt.HoldDuration
    pcall(function() prompt.HoldDuration = 0 end)
    pcall(function() fireproximityprompt(prompt) end)
    task.defer(function()
        if prompt and prompt.Parent then
            pcall(function() prompt.HoldDuration = oldHold end)
        end
    end)
    return true
end

-- Placement view builder using game's own PlaceLogic
local function buildPlaceView()
    local lot = getLotModel()
    local lotId = getLotId()
    local snap = getSnap()
    if not lot or not lotId then return nil end

    local lotCf = Layout.lotCFrame(lotId)
    local owned = {}
    for _, z in ipairs((snap and snap.zones) or { "A" }) do
        owned[z] = true
    end
    local busy = {}
    for _, uid in ipairs((snap and snap.busy) or {}) do
        busy[uid] = true
    end
    return {
        owned = owned,
        colliders = PlaceLogic.shellRects(lot, lotCf),
        objects = PlaceLogic.records(lot:FindFirstChild("Objects")),
        busy = busy,
        surfaces = PlaceLogic.surfaces(lot, lotCf),
        lotCf = lotCf,
        model = lot,
        top = PlaceLogic.topFloor(owned),
    }
end

local blockedPoseUntil = {}
local noPoseUntil = {}

local function poseKey(itemId, pose)
    if not pose then return "" end
    return string.format("%s:%.2f:%.2f:%.2f:%s", tostring(itemId), tonumber(pose.x) or 0, tonumber(pose.z) or 0, tonumber(pose.r) or 0, tostring(pose.p or ""))
end

local function findPoseForItem(itemId, view)
    local item = Catalog.BY_ID[itemId]
    if not item or not view then return nil end
    if noPoseUntil[itemId] and os.clock() < noPoseUntil[itemId] then
        return nil
    end

    -- Socket items (CPU, console, monitor/TV, keyboard, mouse, seat)
    if item.place == "socket" or item.kind == "seat" then
        for _, rec in pairs(view.objects) do
            local def = Catalog.BY_ID[rec.id]
            if def and def.kind == "desk" then
                local res = PlaceLogic.socket(item, rec, view)
                if res and res.ok and res.pose then
                    return res.pose
                end
            end
        end
        return nil
    end

    -- Wall items
    if item.place == "wall" then
        for _, surf in ipairs(view.surfaces) do
            if view.owned[surf.zid] then
                local step = 0.5
                for c = surf.a + 0.4, surf.b - 0.4, step do
                    local res = PlaceLogic.wall(item, surf, c, item.mountY or 1.6, view)
                    if res and res.ok and res.pose then
                        return res.pose
                    end
                end
            end
        end
        return nil
    end

    -- Floor items (desks, appliances, bins, arcade, decor) with frame-budget yields
    local rots = { math.pi / 2, -math.pi / 2, 0, math.pi }
    local checks = 0
    for _, zId in ipairs((getSnap() and getSnap().zones) or { "A" }) do
        local z = Content.ZONE_BY_ID[zId]
        if z and not z.outdoor then
            local f = z.floor or 1
            for x = z.x0 + 0.5, z.x1 - 0.5, 0.5 do
                for zc = z.z0 + 0.5, z.z1 - 0.5, 0.5 do
                    for _, r in ipairs(rots) do
                        local candPose = { x = x, z = zc, r = r, f = (f > 1) and f or nil }
                        local k = poseKey(itemId, candPose)
                        if not (blockedPoseUntil[k] and os.clock() < blockedPoseUntil[k]) then
                            checks += 1
                            if checks % 40 == 0 then
                                task.wait()
                                if not isAlive() then return nil end
                            end
                            local ok = PlaceLogic.validate(itemId, { x = x, z = zc, r = r, f = f }, view)
                            if ok then
                                return candPose
                            end
                        end
                    end
                end
            end
        end
    end
    noPoseUntil[itemId] = os.clock() + 5
    return nil
end

-- State flags
local S_FLAGS = {
    autoOpen = false,
    autoDayContinue = true,
    autoOfflineClaim = true,
    autoServeQueue = false,
    autoFairPrice = false,
    autoClean = false,
    autoRepair = false,
    autoCookDeliver = false,
    autoRestock = false,
    restockThreshold = 5,
    instantPrompt = false,

    -- Smart Progression
    smartEnabled = false,
    smartReserve = 50000,
    smartPlaceInv = true,
    smartInternet = true,
    smartLicenses = true,
    smartStaff = true,
    smartComplete = true,
    smartUpgrade = true,
    smartExpandDesks = true,
    smartExpandRooms = true,
    smartAppliances = true,
    smartSellJunk = false,

    -- Town & Shops
    autoTownRare = false,
    autoCards = false,
    autoGifts = false,
    autoQuests = false,
    autoByteCraft = false,

    -- Visuals & Misc
    espLife = false,
    espTasks = false,
    walkSpeed = 12.6,
    antiAfk = true,
}

-- Load Rayfield Gen2
local Rayfield = loadstring(game:HttpGet("https://sirius.menu/gen2"))()
local window = Rayfield:CreateWindow({
    name = "Warnetopia Hub",
    subtitle = "Smart Progression & Full Automation",
    sidebarLayout = true,
    configuration = {
        autoSave = true,
        autoLoad = true,
        folderName = "WarnetopiaHub",
        fileName = "config",
    },
})

onCleanup(function()
    pcall(function() window:Unload() end)
end)

local function notify(title, content)
    pcall(function()
        window:Notify({ title = title, content = content })
    end)
end

-- Keep Rayfield Gen2 window inside viewport so it never sticks off-screen
local cachedRayfieldFrame = nil
local function getRayfieldFrame()
    if cachedRayfieldFrame and cachedRayfieldFrame.Parent then
        return cachedRayfieldFrame
    end
    if setthreadidentity then pcall(setthreadidentity, 8) end
    local ok, res = pcall(function()
        local hui = (gethui and gethui()) or game:GetService("CoreGui")
        if not hui then return nil end
        for _, sg in ipairs(hui:GetChildren()) do
            if sg:IsA("ScreenGui") then
                local f = sg:FindFirstChild("Warnetopia Hub")
                if f and f:IsA("GuiObject") then
                    return f
                end
            end
        end
        return nil
    end)
    if ok and res then
        cachedRayfieldFrame = res
    end
    return ok and res or nil
end

local function clampWindow(forceCenter)
    if setthreadidentity then pcall(setthreadidentity, 8) end
    pcall(function()
        local f = getRayfieldFrame()
        local cam = workspace.CurrentCamera
        if not f or not cam then return end
        local vp = cam.ViewportSize
        if vp.X <= 0 or vp.Y <= 0 then return end
        local sz = f.AbsoluteSize
        local anc = f.AnchorPoint
        if forceCenter then
            f.Position = UDim2.fromOffset(math.round(vp.X * 0.5), math.round(vp.Y * 0.5))
            return
        end
        local minX = sz.X * anc.X + 12
        local maxX = math.max(minX, vp.X - sz.X * (1 - anc.X) - 12)
        local minY = sz.Y * anc.Y + 12
        local maxY = math.max(minY, vp.Y - sz.Y * (1 - anc.Y) - 12)
        local top = f.AbsolutePosition.Y
        local left = f.AbsolutePosition.X
        if top < 8 or top + sz.Y > vp.Y - 8 or left < 8 or left + sz.X > vp.X - 8 then
            local cx = math.clamp(left + sz.X * anc.X, minX, maxX)
            local cy = math.clamp(top + sz.Y * anc.Y, minY, maxY)
            f.Position = UDim2.fromOffset(math.round(cx), math.round(cy))
        end
    end)
end

task.defer(function()
    task.wait(0.25)
    clampWindow(true)
end)

-- Track failed buys / placements so Smart Progression never gets stuck on one item
local blockedBuyUntil = {}
local recentBuyAt = {}
local lastBuyAttemptId = nil
local lastBuyAttemptAt = 0
local lastPlaceKey = nil
local lastPlaceAt = 0

local function markBuyAttempt(id)
    lastBuyAttemptId = id
    lastBuyAttemptAt = os.clock()
    recentBuyAt[id] = os.clock()
end

local function markPlaceAttempt(id, pose)
    lastPlaceKey = poseKey(id, pose)
    lastPlaceAt = os.clock()
end

trackConn(Remotes:WaitForChild("Toast").OnClientEvent, function(data)
    if type(data) == "table" and data.bad then
        if lastBuyAttemptId and (os.clock() - lastBuyAttemptAt < 2.5) then
            blockedBuyUntil[lastBuyAttemptId] = os.clock() + 45
        end
        if lastPlaceKey and (os.clock() - lastPlaceAt < 2.5) then
            blockedPoseUntil[lastPlaceKey] = os.clock() + 120
        end
    end
end)

trackConn(Remotes:WaitForChild("PlaceResult").OnClientEvent, function(res)
    if type(res) == "table" and res.ok == false and lastPlaceKey and (os.clock() - lastPlaceAt < 2.5) then
        blockedPoseUntil[lastPlaceKey] = os.clock() + 120
    end
end)

local function isOsShopBuyable(id, item, snap)
    if not item or not item.price or item.price <= 0 then return false end
    if item.town or item.retired or item.secret or item.showcase or item.needsHome or item.exclusive then return false end
    if Catalog.isMahakarya and Catalog.isMahakarya(id) then return false end
    if item.plus and not (snap and snap.plus) then return false end
    if item.vip and not (snap and snap.vip) then return false end
    if blockedBuyUntil[id] and os.clock() < blockedBuyUntil[id] then return false end
    return true
end

-- Helper to locate item upgrade tiers by slot/kind
local function getUnlockedByKind(kind, maxLevel, snap)
    local list = {}
    for id, item in pairs(Catalog.BY_ID) do
        if item.kind == kind and isOsShopBuyable(id, item, snap) then
            if (item.level or 1) <= maxLevel then
                table.insert(list, item)
            end
        end
    end
    table.sort(list, function(a, b)
        if (a.tier or 0) ~= (b.tier or 0) then
            return (a.tier or 0) > (b.tier or 0)
        end
        return (a.price or 0) > (b.price or 0)
    end)
    return list
end

local function itemScore(item)
    if not item then return 0 end
    return (item.tier or 0) * 10000000 + (item.price or 0)
end

-- =========================================================
-- TAB 1: DASHBOARD
-- =========================================================
local tabHome = window:CreateTab({ name = "Dashboard" })

local statMoney = tabHome:CreateStat({ name = "Cash", prefix = "Rp ", value = 0, compact = true })
local statLevel = tabHome:CreateStat({ name = "Level", value = 1, compact = true })
local statStations = tabHome:CreateStat({ name = "Active Stations", value = 0, compact = true })
local statSessions = tabHome:CreateStat({ name = "Active Sessions", value = 0, compact = true })

local statusText = tabHome:CreateText({
    name = "Warnet Status",
    text = "Waiting for snapshot...",
})

tabHome:CreateDivider({ text = "Quick Controls" })

tabHome:CreateToggle({
    name = "Auto Open Warnet",
    description = "Automatically opens warnet during operating hours.",
    flag = "AutoOpen",
    value = false,
    callback = function(v) S_FLAGS.autoOpen = v end,
})

tabHome:CreateToggle({
    name = "Auto Dismiss Day Report",
    description = "Automatically continues to next day when report pops up.",
    flag = "AutoDayContinue",
    value = true,
    callback = function(v) S_FLAGS.autoDayContinue = v end,
})

tabHome:CreateToggle({
    name = "Auto Claim Offline Earnings",
    flag = "AutoOfflineClaim",
    value = true,
    callback = function(v) S_FLAGS.autoOfflineClaim = v end,
})

tabHome:CreateButton({
    name = "Toggle Open / Close Warnet",
    callback = function()
        local snap = getSnap()
        if snap then
            sendAction("setOpen", { open = not snap.open })
        end
    end,
})

tabHome:CreateButton({
    name = "Open WarnetOS (Remote)",
    callback = function()
        local w = findWindowsRef()
        if w and w.openOS then
            w:openOS()
        else
            sendAction("openOS", {})
        end
    end,
})

tabHome:CreateButton({
    name = "Claim Group Reward",
    callback = function()
        sendAction("groupClaim", { status = "Joined" })
        notify("Group Reward", "Sent groupClaim request.")
    end,
})

tabHome:CreateButton({
    name = "Save Progress Now",
    callback = function()
        sendAction("saveNow", {})
        notify("Saved", "Requested server save.")
    end,
})

tabHome:CreateButton({
    name = "Center UI Window",
    callback = function()
        clampWindow(true)
    end,
})

-- =========================================================
-- TAB 2: AUTO FARM
-- =========================================================
local tabFarm = window:CreateTab({ name = "Auto Farm" })

tabFarm:CreateToggle({
    name = "Auto Serve & Assign Queue",
    description = "Automatically assigns queued customers to available stations.",
    flag = "AutoServeQueue",
    value = false,
    callback = function(v) S_FLAGS.autoServeQueue = v end,
})

tabFarm:CreateToggle({
    name = "Auto Fair Pricing",
    description = "Keeps all PC & Console hourly prices at optimal fair price.",
    flag = "AutoFairPrice",
    value = false,
    callback = function(v) S_FLAGS.autoFairPrice = v end,
})

tabFarm:CreateToggle({
    name = "Auto Clean Trash",
    description = "Cleans trash in your warnet automatically.",
    flag = "AutoClean",
    value = false,
    callback = function(v) S_FLAGS.autoClean = v end,
})

tabFarm:CreateToggle({
    name = "Auto Repair Broken PCs/Consoles",
    description = "Repairs broken stations in your warnet automatically.",
    flag = "AutoRepair",
    value = false,
    callback = function(v) S_FLAGS.autoRepair = v end,
})

tabFarm:CreateToggle({
    name = "Auto Cook & Deliver Cafe Orders",
    description = "Cooks ordered snacks/drinks and delivers to customers.",
    flag = "AutoCookDeliver",
    value = false,
    callback = function(v) S_FLAGS.autoCookDeliver = v end,
})

tabFarm:CreateToggle({
    name = "Instant ProximityPrompts",
    description = "Sets HoldDuration to 0 on all prompts.",
    flag = "InstantPrompt",
    value = false,
    callback = function(v) S_FLAGS.instantPrompt = v end,
})

tabFarm:CreateDivider({ text = "Cafe Stock" })

tabFarm:CreateToggle({
    name = "Auto Restock Food & Drinks",
    description = "Buys stock packs when any unlocked menu item drops below threshold.",
    flag = "AutoRestock",
    value = false,
    callback = function(v) S_FLAGS.autoRestock = v end,
})

tabFarm:CreateSlider({
    name = "Restock Threshold",
    range = { 1, 30 },
    increment = 1,
    value = 5,
    flag = "RestockThreshold",
    callback = function(v) S_FLAGS.restockThreshold = v end,
})

tabFarm:CreateButton({
    name = "Set Fair Prices Now",
    callback = function()
        sendAction("priceFairAll", {})
        notify("Pricing", "Applied fair price to all tiers.")
    end,
})

-- =========================================================
-- TAB 3: SMART PROGRESSION
-- =========================================================
local tabSmart = window:CreateTab({ name = "Smart Progression" })

local smartLogText = tabSmart:CreateText({
    name = "Smart Engine Status",
    text = "Idle. Enable Smart Progression or run 1 step.",
})

local function logSmart(msg)
    pcall(function() smartLogText:Set(msg) end)
end

tabSmart:CreateToggle({
    name = "Enable Smart Progression (Autopilot)",
    description = "Auto-places inventory, upgrades internet/licenses/parts, hires staff, expands stations & rooms.",
    flag = "SmartEnabled",
    value = false,
    callback = function(v) S_FLAGS.smartEnabled = v end,
})

tabSmart:CreateSlider({
    name = "Cash Reserve (x1,000 Rp)",
    description = "Smart Progression keeps at least this much cash for repairs/bills.",
    range = { 0, 5000 },
    increment = 50,
    value = 50,
    suffix = "k",
    flag = "SmartReserve",
    callback = function(v) S_FLAGS.smartReserve = v * 1000 end,
})

tabSmart:CreateDivider({ text = "Smart Modules" })

tabSmart:CreateToggle({ name = "Auto Place & Swap Better Inventory", flag = "SmartPlaceInv", value = true, callback = function(v) S_FLAGS.smartPlaceInv = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Internet Plan", flag = "SmartInternet", value = true, callback = function(v) S_FLAGS.smartInternet = v end })
tabSmart:CreateToggle({ name = "Auto Buy Game Licenses", flag = "SmartLicenses", value = true, callback = function(v) S_FLAGS.smartLicenses = v end })
tabSmart:CreateToggle({ name = "Auto Hire Staff", flag = "SmartStaff", value = true, callback = function(v) S_FLAGS.smartStaff = v end })
tabSmart:CreateToggle({ name = "Auto Complete Incomplete Stations", flag = "SmartComplete", value = true, callback = function(v) S_FLAGS.smartComplete = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Existing Station Parts", flag = "SmartUpgrade", value = true, callback = function(v) S_FLAGS.smartUpgrade = v end })
tabSmart:CreateToggle({ name = "Auto Build New Stations", flag = "SmartExpandDesks", value = true, callback = function(v) S_FLAGS.smartExpandDesks = v end })
tabSmart:CreateToggle({ name = "Auto Expand Rooms", flag = "SmartExpandRooms", value = true, callback = function(v) S_FLAGS.smartExpandRooms = v end })
tabSmart:CreateToggle({ name = "Auto Buy Appliances / AC / Bin / Arcade", flag = "SmartAppliances", value = true, callback = function(v) S_FLAGS.smartAppliances = v end })
tabSmart:CreateToggle({ name = "Auto Sell Replaced Parts from Bag", flag = "SmartSellJunk", value = false, callback = function(v) S_FLAGS.smartSellJunk = v end })

-- Smart Progression Step Logic
local lastSmartAction = 0
local function runSmartStep(force)
    if not force and (os.clock() - lastSmartAction < 1.2) then return false end
    local snap = getSnap()
    if not snap then return false end
    local view = buildPlaceView()
    if not view then return false end

    local level = snap.level or 1
    local money = snap.money or 0
    local spendable = math.max(0, money - S_FLAGS.smartReserve)

    local function act(label, fn)
        lastSmartAction = os.clock()
        logSmart(label)
        fn()
        return true
    end

    -- 1. Place items already in inventory
    if S_FLAGS.smartPlaceInv and snap.inventory then
        -- 1a. Socket items or seats onto desks with empty slots
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                if item and (item.place == "socket" or item.kind == "seat") then
                    local pose = findPoseForItem(itemId, view)
                    if pose then
                        return act("Place from bag: " .. item.name, function()
                            sendAction("place", { item = itemId, pose = pose })
                        end)
                    end
                end
            end
        end

        -- 1b. Swap weaker parts on non-busy desks with better parts in bag
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local invItem = Catalog.BY_ID[itemId]
                if invItem and (invItem.place == "socket" or invItem.kind == "seat") then
                    local sockName = Catalog.SOCKET_OF_KIND[invItem.kind]
                    if sockName then
                        for _, rec in pairs(view.objects) do
                            if rec.p and not view.busy[rec.p] and rec.s == sockName then
                                local curItem = Catalog.BY_ID[rec.id]
                                local desk = view.objects[rec.p]
                                local deskMode = desk and PlaceLogic.stationMode(desk, view)
                                local compatible = true
                                if invItem.kind == "unit_pc" or invItem.kind == "keyboard" or invItem.kind == "mouse" then
                                    compatible = (deskMode ~= "console") and not (desk and Catalog.BY_ID[desk.id].consoleOnly)
                                elseif invItem.kind == "unit_console" or invItem.tvOnly then
                                    compatible = (deskMode ~= "pc")
                                end
                                if compatible and curItem and itemScore(invItem) > itemScore(curItem) then
                                    return act("Swap upgrade: " .. curItem.name .. " -> " .. invItem.name, function()
                                        sendAction("store", { uid = rec.uid })
                                        task.delay(0.35, function()
                                            if isAlive() then
                                                sendAction("place", { item = itemId, pose = { p = rec.p, s = sockName } })
                                            end
                                        end)
                                    end)
                                end
                            end
                        end
                    end
                end
            end
        end

        -- 1c. Place floor/wall items from inventory
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                if item and item.place ~= "stock" and item.place ~= "fixed" and item.place ~= "socket" and item.kind ~= "seat" then
                    if not (item.kind == "decor" and item.cat == "home" and not GameConfig.homeTabOpen(snap.zones)) then
                        local pose = findPoseForItem(itemId, view)
                        if pose then
                            return act("Place floor/wall: " .. item.name, function()
                                markPlaceAttempt(itemId, pose)
                                sendAction("place", { item = itemId, pose = pose })
                            end)
                        end
                    end
                end
            end
        end
    end

    -- 2. Upgrade Internet Plan if capacity tight
    if S_FLAGS.smartInternet and snap.internet then
        local activeStations = 0
        for _, st in ipairs(snap.stations or {}) do
            if st.complete and st.mode == "pc" then
                activeStations = activeStations + 1
            end
        end
        local curPlan = Content.PLAN_BY_ID[snap.internet]
        local curCap = curPlan and curPlan.cap or 4
        if activeStations >= curCap - 1 or (snap.busyPc and snap.busyPc >= curCap) then
            for _, plan in ipairs(Content.INTERNET_PLANS) do
                if plan.cap > curCap and level >= (plan.level or 1) and spendable >= (plan.install or 0) then
                    if not plan.floor or GameConfig.floorOpen(plan.floor) then
                        local fits = true
                        if plan.floor == 2 and not view.owned.F then fits = false end
                        if fits then
                            return act("Upgrade Internet -> " .. plan.name, function()
                                sendAction("plan", { id = plan.id })
                            end)
                        end
                    end
                end
            end
        end
    end

    -- 3. Buy Game Licenses
    if S_FLAGS.smartLicenses then
        local ownedLic = {}
        for _, id in ipairs(snap.licenses or {}) do ownedLic[id] = true end
        local bestGame = nil
        for _, g in ipairs(Content.GAMES) do
            if not ownedLic[g.id] and level >= (g.level or 1) and spendable >= (g.price or 0) then
                if not bestGame or (g.pop or 0) > (bestGame.pop or 0) or ((g.pop == bestGame.pop) and (g.price < bestGame.price)) then
                    bestGame = g
                end
            end
        end
        if bestGame then
            return act("Buy License: " .. bestGame.name, function()
                sendAction("license", { id = bestGame.id })
            end)
        end
    end

    -- 4. Hire Staff
    if S_FLAGS.smartStaff then
        local roleCounts = {}
        for _, st in ipairs(snap.staff or {}) do
            roleCounts[st.role] = (roleCounts[st.role] or 0) + 1
        end
        for _, role in ipairs(Content.STAFF_ROLES) do
            if level >= (role.level or 1) and (roleCounts[role.id] or 0) == 0 and spendable >= (role.hireCost or 0) then
                return act("Hire Staff: " .. role.name, function()
                    sendAction("hire", { role = role.id })
                end)
            end
        end
    end

    -- 5. Complete Incomplete Stations
    if S_FLAGS.smartComplete then
        for _, rec in pairs(view.objects) do
            local def = Catalog.BY_ID[rec.id]
            if def and def.kind == "desk" and not view.busy[rec.uid] then
                local mode = PlaceLogic.stationMode(rec, view)
                local neededKinds
                if mode == "console" or def.consoleOnly then
                    neededKinds = { "unit_console", "display", "seat" }
                else
                    neededKinds = { "unit_pc", "display", "keyboard", "mouse", "seat" }
                end
                for _, nk in ipairs(neededKinds) do
                    local sockName = Catalog.SOCKET_OF_KIND[nk]
                    if sockName and not PlaceLogic.childOf(rec, sockName, view) then
                        local candidates = getUnlockedByKind(nk, level, snap)
                        for _, cand in ipairs(candidates) do
                            local okSocket = PlaceLogic.socket(cand, rec, view)
                            if okSocket and okSocket.ok and spendable >= cand.price then
                                return act("Complete Desk: buy " .. cand.name, function()
                                    markBuyAttempt(cand.id)
                                    sendAction("buy", { id = cand.id })
                                end)
                            end
                        end
                    end
                end
            end
        end
    end

    -- 6. Buy Essentials (trash_bin, ac_unit, appliances, arcade)
    if S_FLAGS.smartAppliances then
        local placedCounts = {}
        for _, rec in pairs(view.objects) do
            placedCounts[rec.id] = (placedCounts[rec.id] or 0) + 1
        end
        local priorityIds = { "trash_bin", "ac_unit", "snack_rack", "fridge", "stove", "coffee_machine", "arcade" }
        for _, id in ipairs(priorityIds) do
            local item = Catalog.BY_ID[id]
            if item and isOsShopBuyable(id, item, snap) and (placedCounts[id] or 0) == 0 and (snap.inventory[id] or 0) == 0 and level >= (item.level or 1) and spendable >= item.price then
                if findPoseForItem(id, view) then
                    return act("Buy Facility: " .. item.name, function()
                        markBuyAttempt(id)
                        sendAction("buy", { id = id })
                    end)
                end
            end
        end
    end

    -- 7. Upgrade lowest-tier part on existing non-busy desks (BUY FIRST -> Step 1b swaps safely)
    if S_FLAGS.smartUpgrade then
        local bestUpgrade = nil
        for _, rec in pairs(view.objects) do
            if rec.p and not view.busy[rec.p] then
                local cur = Catalog.BY_ID[rec.id]
                if cur and (cur.kind == "unit_pc" or cur.kind == "display" or cur.kind == "keyboard" or cur.kind == "mouse" or cur.kind == "seat" or cur.kind == "unit_console") then
                    local candidates = getUnlockedByKind(cur.kind, level, snap)
                    for _, cand in ipairs(candidates) do
                        if itemScore(cand) > itemScore(cur) and spendable >= cand.price then
                            local desk = view.objects[rec.p]
                            local mode = desk and PlaceLogic.stationMode(desk, view)
                            local okMode = not (mode == "pc" and cand.tvOnly) and not (mode == "console" and (cand.kind == "unit_pc" or cand.kind == "keyboard" or cand.kind == "mouse"))
                            if okMode then
                                local gain = itemScore(cand) - itemScore(cur)
                                if not bestUpgrade or cand.price < bestUpgrade.cand.price then
                                    bestUpgrade = { rec = rec, cur = cur, cand = cand, gain = gain }
                                end
                            end
                        end
                    end
                end
            end
        end
        if bestUpgrade then
            return act("Upgrade Part: buy " .. bestUpgrade.cand.name .. " (replaces " .. bestUpgrade.cur.name .. ")", function()
                markBuyAttempt(bestUpgrade.cand.id)
                sendAction("buy", { id = bestUpgrade.cand.id })
            end)
        end
    end

    -- 8. Expand Desks (if space exists in owned rooms)
    if S_FLAGS.smartExpandDesks then
        local desks = getUnlockedByKind("desk", level, snap)
        local chosenDesk = nil
        for _, d in ipairs(desks) do
            if not d.consoleOnly and spendable >= d.price + 280000 then
                if findPoseForItem(d.id, view) then
                    chosenDesk = d
                    break
                end
            end
        end
        if chosenDesk then
            return act("Expand Station: buy " .. chosenDesk.name, function()
                markBuyAttempt(chosenDesk.id)
                sendAction("buy", { id = chosenDesk.id })
            end)
        end
    end

    -- 9. Expand Rooms
    if S_FLAGS.smartExpandRooms then
        for _, z in ipairs(Content.ZONES) do
            if not view.owned[z.id] and (z.price or 0) > 0 and level >= (z.level or 1) and spendable >= z.price then
                local canBuy = false
                if z.needs then
                    canBuy = true
                    for _, req in ipairs(z.needs) do
                        if not view.owned[req] then canBuy = false break end
                    end
                elseif z.adj then
                    for _, adjId in ipairs(z.adj) do
                        if view.owned[adjId] then canBuy = true break end
                    end
                end
                if canBuy and GameConfig.floorOpen(z.floor or 1) then
                    return act("Buy Room: " .. (z.buyName or z.name), function()
                        sendAction("buyRoom", { zone = z.id })
                    end)
                end
            end
        end
    end

    -- 10. Sell extra/replaced common parts from bag if enabled (never sell rare/mahakarya/recent buys)
    if S_FLAGS.smartSellJunk and snap.inventory then
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                local recent = recentBuyAt[itemId] and (os.clock() - recentBuyAt[itemId] < 6)
                if item and item.price and item.price > 0 and item.place ~= "stock" and not item.rarity and not item.secret and not item.showcase and not (Catalog.isMahakarya and Catalog.isMahakarya(itemId)) and not recent then
                    return act("Sell Bag Item: " .. item.name .. " x" .. qty, function()
                        sendAction("sellBag", { id = itemId, qty = qty })
                    end)
                end
            end
        end
    end

    return false
end

tabSmart:CreateButton({
    name = "Run 1 Smart Step Now",
    callback = function()
        task.spawn(function()
            if not runSmartStep(true) then
                logSmart("No affordable/valid smart upgrade right now.")
            end
        end)
    end,
})

-- =========================================================
-- TAB 4: AUTO BUY & TOWN
-- =========================================================
local tabTown = window:CreateTab({ name = "Auto Buy & Town" })

-- Build sorted catalog list for dropdown
local catalogOptions = {}
local optionToId = {}
do
    local sorted = {}
    for id, item in pairs(Catalog.BY_ID) do
        if isOsShopBuyable(id, item, getSnap()) then
            table.insert(sorted, item)
        end
    end
    table.sort(sorted, function(a, b)
        if (a.cat or "") ~= (b.cat or "") then return (a.cat or "") < (b.cat or "") end
        return (a.price or 0) < (b.price or 0)
    end)
    for _, item in ipairs(sorted) do
        local label = string.format("%s [%s | Lv%d | Rp %s]", item.name, item.kind or item.cat or "?", item.level or 1, tostring(item.price))
        table.insert(catalogOptions, label)
        optionToId[label] = item.id
    end
end

local selectedBuyItemId = optionToId[catalogOptions[1]]
tabTown:CreateDropdown({
    name = "Select Catalog Item",
    options = catalogOptions,
    value = catalogOptions[1],
    forgetState = true,
    callback = function(sel)
        selectedBuyItemId = optionToId[sel]
    end,
})

tabTown:CreateButton({
    name = "Buy Selected Item",
    callback = function()
        if selectedBuyItemId then
            sendAction("buy", { id = selectedBuyItemId })
        end
    end,
})

tabTown:CreateButton({
    name = "Buy & Auto-Place Selected",
    callback = function()
        if not selectedBuyItemId then return end
        sendAction("buy", { id = selectedBuyItemId })
        task.delay(0.45, function()
            local view = buildPlaceView()
            local pose = view and findPoseForItem(selectedBuyItemId, view)
            if pose then
                sendAction("place", { item = selectedBuyItemId, pose = pose })
            else
                notify("Auto-Place", "Bought to bag; no valid free pose found.")
            end
        end)
    end,
})

tabTown:CreateDivider({ text = "Town Life & Rare Items" })

tabTown:CreateToggle({
    name = "Auto Collect Rare Cards",
    description = "Walks to spawned Rare Cards in town and collects them.",
    flag = "AutoCards",
    value = false,
    callback = function(v) S_FLAGS.autoCards = v end,
})

tabTown:CreateToggle({
    name = "Auto Collect Town Gifts",
    description = "Walks to spawned Gift Boxes in town and collects them.",
    flag = "AutoGifts",
    value = false,
    callback = function(v) S_FLAGS.autoGifts = v end,
})

tabTown:CreateToggle({
    name = "Auto Town Citizen Quests",
    description = "Accepts town quests, catches stray cats, buys warung fetch orders, and hands in.",
    flag = "AutoQuests",
    value = false,
    callback = function(v) S_FLAGS.autoQuests = v end,
})

tabTown:CreateToggle({
    name = "Auto Buy Town Store Rare Items (-10%)",
    description = "Buys langka/sangat_langka items in town stores when affordable.",
    flag = "AutoTownRare",
    value = false,
    callback = function(v) S_FLAGS.autoTownRare = v end,
})

local function getTownStorePos(storeId)
    local store = Stores[storeId]
    local targetName = store and store.name or ""
    local map = workspace:FindFirstChild("Map")
    local town = map and map:FindFirstChild("Town")
    local spots = town and town:FindFirstChild("Spots")
    if spots then
        for _, s in ipairs(spots:GetChildren()) do
            local p = s:FindFirstChildOfClass("ProximityPrompt")
            if p and string.find(p.ObjectText or "", targetName, 1, true) then
                return s:GetPivot().Position
            end
        end
    end
    return nil
end

local function getWarungPos(warungId)
    local map = workspace:FindFirstChild("Map")
    local town = map and map:FindFirstChild("Town")
    local spots = town and town:FindFirstChild("Spots")
    if spots then
        for _, s in ipairs(spots:GetChildren()) do
            if s:GetAttribute("Kind") == "warung" and s:GetAttribute("Id") == warungId then
                return s:GetPivot().Position
            end
        end
    end
    return nil
end

local navTargets = {
    "My Warnet (Operator Desk)",
    "Toko Komputer Jaya",
    "Mebel Jati",
    "Galeri Dekorasi",
    "Toko Alat Kafe",
    "Minimart 24",
    "Rumah Idaman",
    "Warung Kopi",
    "Nasi Padang",
    "Bakso Mas Tono",
    "Es Teh Segar",
    "Professor Byte",
}
local selectedNav = navTargets[1]

tabTown:CreateDropdown({
    name = "Navigate Destination",
    options = navTargets,
    value = navTargets[1],
    forgetState = true,
    callback = function(sel) selectedNav = sel end,
})

tabTown:CreateButton({
    name = "Safe-Walk To Destination",
    callback = function()
        task.spawn(function()
            local pos = nil
            if selectedNav == "My Warnet (Operator Desk)" then
                local lot = getLotModel()
                local op = lot and lot:FindFirstChild("Objects") and lot.Objects:FindFirstChild("operator_desk")
                pos = op and op:GetPivot().Position or (Layout.lotCFrame(getLotId()).Position + Vector3.new(3 * S, 0, 2.3 * S))
            elseif selectedNav == "Professor Byte" then
                local bs = workspace:FindFirstChild("ByteSign")
                pos = bs and bs:GetPivot().Position
            elseif selectedNav == "Toko Komputer Jaya" then pos = getTownStorePos("computer")
            elseif selectedNav == "Mebel Jati" then pos = getTownStorePos("furniture")
            elseif selectedNav == "Galeri Dekorasi" then pos = getTownStorePos("decor")
            elseif selectedNav == "Toko Alat Kafe" then pos = getTownStorePos("kitchen")
            elseif selectedNav == "Minimart 24" then pos = getTownStorePos("minimart")
            elseif selectedNav == "Rumah Idaman" then pos = getTownStorePos("home")
            elseif selectedNav == "Warung Kopi" then pos = getWarungPos("kopi")
            elseif selectedNav == "Nasi Padang" then pos = getWarungPos("padang")
            elseif selectedNav == "Bakso Mas Tono" then pos = getWarungPos("bakso")
            elseif selectedNav == "Es Teh Segar" then pos = getWarungPos("esteh")
            end
            if pos then
                notify("Navigating", "Safe-walking to " .. selectedNav)
                safeWalkTo(pos, 5, 35)
                notify("Arrived", "Reached " .. selectedNav)
            else
                notify("Navigation", "Could not find " .. selectedNav)
            end
        end)
    end,
})

-- =========================================================
-- TAB 5: PROFESSOR BYTE, ESP & MISC
-- =========================================================
local tabMisc = window:CreateTab({ name = "Byte, ESP & Misc" })

local byteStatusText = tabMisc:CreateText({
    name = "Professor Byte",
    text = "Checking Byte status...",
})

tabMisc:CreateButton({
    name = "Claim Ready Byte Craft",
    callback = function() sendAction("byteClaim", {}) end,
})

tabMisc:CreateButton({
    name = "Resume Byte Summon",
    callback = function() sendAction("byteSummonResume", {}) end,
})

tabMisc:CreateToggle({
    name = "Auto Craft Affordable Byte Offers",
    flag = "AutoByteCraft",
    value = false,
    callback = function(v) S_FLAGS.autoByteCraft = v end,
})

tabMisc:CreateDivider({ text = "Visuals (ESP)" })

tabMisc:CreateToggle({
    name = "Rare Card & Gift ESP",
    description = "Highlights spawned Rare Cards and Gifts in town.",
    flag = "EspLife",
    value = false,
    callback = function(v) S_FLAGS.espLife = v end,
})

tabMisc:CreateToggle({
    name = "Warnet Tasks ESP",
    description = "Highlights trash, broken stations, and food orders in your warnet.",
    flag = "EspTasks",
    value = false,
    callback = function(v) S_FLAGS.espTasks = v end,
})

tabMisc:CreateDivider({ text = "Player & Misc" })

tabMisc:CreateSlider({
    name = "WalkSpeed",
    description = "Default 12.6. Safe MOVE_GUARD max is ~16.3; higher speeds may rubberband.",
    range = { 10, 40 },
    increment = 0.5,
    value = 12.6,
    flag = "WalkSpeed",
    callback = function(v) S_FLAGS.walkSpeed = v end,
})

tabMisc:CreateToggle({
    name = "Anti-AFK",
    flag = "AntiAfk",
    value = true,
    callback = function(v) S_FLAGS.antiAfk = v end,
})

tabMisc:CreateButton({
    name = "Skip Tutorial",
    callback = function() sendAction("tutSkip", {}) end,
})

tabMisc:CreateButton({
    name = "Center UI Window",
    callback = function() clampWindow(true) end,
})

tabMisc:CreateButton({
    name = "Unload Hub",
    callback = function()
        fullCleanup()
    end,
})

-- =========================================================
-- TAB 6: INFO
-- =========================================================
local tabInfo = window:CreateTab({ name = "Info" })

tabInfo:CreateText({
    name = "Warnetopia Hub",
    text = "Dibuat oleh: Aripaja\nUI: Rayfield Gen2",
})

tabInfo:CreateText({
    name = "Loadstring",
    text = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/luckyckz/warnetopia-hub/main/warnetopia_hub.luau"))()',
})

tabInfo:CreateButton({
    name = "Copy Loadstring",
    callback = function()
        local ls = 'loadstring(game:HttpGet("https://raw.githubusercontent.com/luckyckz/warnetopia-hub/main/warnetopia_hub.luau"))()'
        if setclipboard then
            setclipboard(ls)
            notify("Copied", "Loadstring copied to clipboard.")
        else
            notify("Loadstring", ls)
        end
    end,
})

-- =========================================================
-- BACKGROUND WORKERS & ESP RENDERING
-- =========================================================

-- Anti-AFK
trackConn(LocalPlayer.Idled, function()
    if S_FLAGS.antiAfk then
        pcall(function()
            VirtualUser:CaptureController()
            VirtualUser:ClickButton2(Vector2.new())
        end)
    end
end)

-- WalkSpeed & Event-Driven Instant Prompt Enforcer
trackConn(workspace.DescendantAdded, function(d)
    if S_FLAGS.instantPrompt and d:IsA("ProximityPrompt") and d.HoldDuration ~= 0 then
        d.HoldDuration = 0
    end
end)

local lastInstantApply = false
task.spawn(function()
    while isAlive() do
        local _, _, hum = getCharacterParts()
        if hum and not movingLock and math.abs(hum.WalkSpeed - S_FLAGS.walkSpeed) > 0.2 then
            hum.WalkSpeed = S_FLAGS.walkSpeed
        end
        if S_FLAGS.instantPrompt and not lastInstantApply then
            lastInstantApply = true
            for _, d in ipairs(workspace:GetDescendants()) do
                if d:IsA("ProximityPrompt") and d.HoldDuration ~= 0 then
                    d.HoldDuration = 0
                end
            end
        elseif not S_FLAGS.instantPrompt then
            lastInstantApply = false
        end
        task.wait(0.4)
    end
end)

-- ESP Manager (uses clean Highlights tagged with _WHUB_ESP)
local espFolder = Instance.new("Folder")
espFolder.Name = "WHUB_ESP"
espFolder.Parent = game:GetService("CoreGui")
onCleanup(function()
    pcall(function() espFolder:Destroy() end)
end)

local function ensureEspTag(adornee, key, label, color)
    if not adornee or not adornee.Parent then return end
    local existing = espFolder:FindFirstChild(key)
    if existing then
        existing.Adornee = adornee
        return
    end
    local hl = Instance.new("Highlight")
    hl.Name = key
    hl.Adornee = adornee
    hl.FillColor = color
    hl.OutlineColor = Color3.new(1, 1, 1)
    hl.FillTransparency = 0.45
    hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    hl.Parent = espFolder

    local bb = Instance.new("BillboardGui")
    bb.Name = "Tag"
    bb.Adornee = adornee
    bb.Size = UDim2.fromOffset(140, 28)
    bb.StudsOffset = Vector3.new(0, 2.5, 0)
    bb.AlwaysOnTop = true
    bb.Parent = hl

    local tl = Instance.new("TextLabel")
    tl.Size = UDim2.fromScale(1, 1)
    tl.BackgroundTransparency = 0.35
    tl.BackgroundColor3 = Color3.fromRGB(15, 18, 26)
    tl.TextColor3 = color
    tl.Font = Enum.Font.GothamBold
    tl.TextSize = 13
    tl.Text = label
    tl.Parent = bb
    local corner = Instance.new("UICorner", tl)
    corner.CornerRadius = UDim.new(0, 6)
end

task.spawn(function()
    while isAlive() do
        local keep = {}
        if S_FLAGS.espLife then
            local cl = workspace:FindFirstChild("ClientLife")
            if cl then
                for _, c in ipairs(cl:GetChildren()) do
                    if c.Name == "RareCard" or c.Name == "Gift" then
                        local k = "life_" .. c.Name .. "_" .. tostring(c:GetDebugId())
                        keep[k] = true
                        ensureEspTag(c, k, c.Name == "RareCard" and "Rare Card" or "Gift Box", c.Name == "RareCard" and Color3.fromRGB(90, 240, 130) or Color3.fromRGB(255, 190, 60))
                    end
                end
            end
        end
        if S_FLAGS.espTasks then
            local lot = getLotModel()
            if lot then
                local objs = lot:FindFirstChild("Objects")
                if objs then
                    for _, o in ipairs(objs:GetChildren()) do
                        if string.sub(o.Name, 1, 6) == "trash_" then
                            local k = "trash_" .. (o:GetAttribute("Uid") or o.Name)
                            keep[k] = true
                            ensureEspTag(o, k, "Trash", Color3.fromRGB(255, 120, 80))
                        else
                            local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                            if p and p.Enabled and string.find(p.ActionText or "", "Perbaiki", 1, true) then
                                local k = "rep_" .. (o:GetAttribute("Uid") or o.Name)
                                keep[k] = true
                                ensureEspTag(o, k, "Repair Needed", Color3.fromRGB(255, 75, 75))
                            end
                        end
                    end
                end
            end
        end
        for _, child in ipairs(espFolder:GetChildren()) do
            if not keep[child.Name] then
                child:Destroy()
            end
        end
        task.wait(0.75)
    end
end)

-- Main Automation & Dashboard Loop
local lastFairCheck = 0
local lastRestockCheck = 0
local lastTownRareCheck = 0

trackConn(Remotes:WaitForChild("DayReport").OnClientEvent, function()
    if S_FLAGS.autoDayContinue then
        task.delay(0.4, function()
            local w = findWindowsRef()
            if w and w.modal and w.modal.Parent and w.closeModal then
                pcall(function() w:closeModal() end)
            end
            sendAction("dayContinue", {})
        end)
    end
end)

task.spawn(function()
    while isAlive() do
        local snap = getSnap()
        if snap then
            -- Dashboard stats
            pcall(function()
                statMoney:Set(snap.money or 0)
                statLevel:Set(snap.level or 1)
                local activeCount = 0
                for _, st in ipairs(snap.stations or {}) do
                    if st.complete and not st.broken then activeCount += 1 end
                end
                statStations:Set(activeCount)
                statSessions:Set(#(snap.sessions or {}))

                local planName = (Content.PLAN_BY_ID[snap.internet] and Content.PLAN_BY_ID[snap.internet].name) or tostring(snap.internet)
                local missionTxt = snap.mission and snap.mission.text or "All missions done!"
                statusText:Set(string.format(
                    "State: %s | Plan: %s | Zones: %s\nQueue: %d | Orders: %d | Staff: %d\nMission: %s",
                    snap.open and "OPEN" or "CLOSED",
                    planName,
                    table.concat(snap.zones or { "A" }, ", "),
                    #(snap.queue or {}),
                    #(snap.orders or {}),
                    #(snap.staff or {}),
                    missionTxt
                ))

                local b = snap.byte or {}
                local bHere = type(ReplicatedStorage:GetAttribute("ByteEnds")) == "number"
                byteStatusText:Set(string.format(
                    "Here: %s | Offers: %d | Active Craft: %s",
                    bHere and "YES" or "NO",
                    #(b.offers or {}),
                    b.crafting and tostring(b.crafting.id) or "None"
                ))
            end)

            -- Auto Offline Claim
            if S_FLAGS.autoOfflineClaim and snap.offline and (snap.offline.money or 0) > 0 then
                sendAction("offlineClaim", {})
            end

            -- Auto Open Warnet
            if S_FLAGS.autoOpen and not snap.open then
                local hour = math.min(1440, (LocalPlayer:GetAttribute("ClockBase") or 480) + (workspace:GetServerTimeNow() - (LocalPlayer:GetAttribute("ClockT0") or 0)) * (LocalPlayer:GetAttribute("ClockRate") or 0)) / 60
                if hour >= GameConfig.OPEN_HOUR and hour < GameConfig.CLOSE_HOUR - 1 then
                    sendAction("setOpen", { open = true })
                end
            end

            -- Auto Serve Queue (only when at least one free complete station exists)
            if S_FLAGS.autoServeQueue and snap.queue and #snap.queue > 0 then
                local hasFree = false
                for _, st in ipairs(snap.stations or {}) do
                    if st.complete and not st.broken and not st.busy then
                        hasFree = true
                        break
                    end
                end
                if hasFree then
                    for _, cust in ipairs(snap.queue) do
                        if cust and cust.id then
                            sendAction("assign", { desk = "auto", id = cust.id })
                            sendAction("serveQueued", { id = cust.id })
                            break
                        end
                    end
                end
            end

            -- Auto Fair Pricing
            if S_FLAGS.autoFairPrice and os.clock() - lastFairCheck > 4 then
                local needFair = false
                for _, row in ipairs(snap.priceRows or {}) do
                    if row.price ~= row.fair then
                        needFair = true
                        break
                    end
                end
                if needFair then
                    lastFairCheck = os.clock()
                    sendAction("priceFairAll", {})
                end
            end

            -- Auto Restock Food & Drinks
            if S_FLAGS.autoRestock and os.clock() - lastRestockCheck > 3 then
                lastRestockCheck = os.clock()
                for _, m in ipairs(snap.menu or {}) do
                    if m.hasAppliance and (m.stock or 0) < S_FLAGS.restockThreshold then
                        for _, item in ipairs(Catalog.ITEMS) do
                            if item.food == m.id and (snap.level or 1) >= (item.level or 1) and (snap.money or 0) >= item.price then
                                sendAction("buy", { id = item.id })
                                break
                            end
                        end
                    end
                end
            end

            -- Auto Byte Craft
            if S_FLAGS.autoByteCraft and snap.byte and snap.byte.offers then
                if snap.byte.ready then
                    sendAction("byteClaim", {})
                elseif not snap.byte.crafting then
                    for slotIdx, offer in ipairs(snap.byte.offers) do
                        if offer and not offer.crafted and (snap.money or 0) >= (offer.fee or 0) then
                            local hasMats = true
                            for reqId, reqQty in pairs(offer.needs or {}) do
                                if (snap.inventory and snap.inventory[reqId] or 0) < reqQty then
                                    hasMats = false
                                    break
                                end
                            end
                            if hasMats then
                                sendAction("byteCraft", { slot = slotIdx, id = offer.id })
                                break
                            end
                        end
                    end
                end
            end

            -- Smart Progression Autopilot (non-blocking; never stalled by world walking)
            if S_FLAGS.smartEnabled then
                pcall(runSmartStep, false)
            end
        end

        clampWindow(false)
        task.wait(0.35)
    end
end)

-- Dedicated World-Walking Worker (Clean, Repair, Cook/Deliver, Town Cards/Gifts/Quests/Rare Buy)
task.spawn(function()
    while isAlive() do
        local snap = getSnap()
        if snap then
            local lot = getLotModel()
            if lot then
                local objs = lot:FindFirstChild("Objects")
                if objs then
                    for _, o in ipairs(objs:GetChildren()) do
                        if not isAlive() then break end
                        if S_FLAGS.autoClean and string.sub(o.Name, 1, 6) == "trash_" then
                            local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                            if p and p.Enabled then
                                triggerPrompt(p, true)
                            end
                        end
                        if S_FLAGS.autoRepair then
                            local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                            if p and p.Enabled and (string.find(p.ActionText or "", "Perbaiki", 1, true) or string.find(p.ObjectText or "", "Perbaiki", 1, true)) then
                                triggerPrompt(p, true)
                            end
                        end
                    end
                end

                -- Auto Cook & Deliver Orders (uses snap.holding)
                if S_FLAGS.autoCookDeliver and snap.orders and #snap.orders > 0 then
                    local ord = snap.orders[1]
                    local foodDef = ord and Content.FOODS[ord.food]
                    if foodDef then
                        if not snap.holding then
                            local targetPrompt = nil
                            if objs then
                                for _, o in ipairs(objs:GetChildren()) do
                                    local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                                    if p and p.Enabled then
                                        local actTxt = (p.ActionText or "") .. " " .. (p.ObjectText or "")
                                        if string.find(actTxt, "Ambil", 1, true) then
                                            targetPrompt = p
                                            break
                                        elseif o.Name == foodDef.appliance and (string.find(actTxt, "Buat", 1, true) or string.find(actTxt, foodDef.name, 1, true)) then
                                            targetPrompt = p
                                        end
                                    end
                                end
                            end
                            if targetPrompt then
                                triggerPrompt(targetPrompt, true)
                            end
                        else
                            local people = lot:FindFirstChild("People")
                            if people then
                                for _, npc in ipairs(people:GetChildren()) do
                                    local p = npc:FindFirstChildWhichIsA("ProximityPrompt", true)
                                    if p and p.Enabled and (string.find(p.ActionText or "", "Antar", 1, true) or string.find(p.ObjectText or "", "Antar", 1, true)) then
                                        triggerPrompt(p, true)
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end

            -- Auto Collect Rare Cards in Town
            if S_FLAGS.autoCards and snap.life and snap.life.cardsOut and #snap.life.cardsOut > 0 then
                local c = snap.life.cardsOut[1]
                local spot = LifeSpots.HIDE_SPOTS[c.spot + 1]
                if spot then
                    local pos = Vector3.new(spot.x * S, spot.y * S, spot.z * S)
                    if safeWalkTo(pos, 6, 30) then
                        sendAction("card", { id = c.card })
                        task.wait(0.35)
                    end
                end
            end

            -- Auto Collect Town Gifts
            if S_FLAGS.autoGifts and snap.life and snap.life.gifts and #snap.life.gifts > 0 then
                local g = snap.life.gifts[1]
                local spot = LifeSpots.HIDE_SPOTS[g.spot + 1]
                if spot then
                    local pos = Vector3.new(spot.x * S, spot.y * S, spot.z * S)
                    if safeWalkTo(pos, 6, 30) then
                        sendAction("gift", { id = g.id })
                        task.wait(0.35)
                    end
                end
            end

            -- Auto Town Citizen Quests
            if S_FLAGS.autoQuests and snap.life then
                local active = snap.life.active
                if not active and snap.life.offers and #snap.life.offers > 0 then
                    local offer = snap.life.offers[1]
                    sendAction("accept", { id = offer.id })
                    task.wait(0.3)
                elseif active then
                    if active.stage == "return" then
                        local gSpot = LifeSpots.GIVER_SPOTS[active.spot + 1]
                        if gSpot and safeWalkTo(Vector3.new(gSpot.x * S, 0, gSpot.z * S), 6, 30) then
                            sendAction("handIn", { id = active.id })
                            task.wait(0.35)
                        end
                    elseif active.type == "cat" and active.stage == "find" then
                        local cSpot = LifeSpots.CAT_SPOTS[active.catSpot + 1]
                        if cSpot and safeWalkTo(Vector3.new(cSpot.x * S, 0, cSpot.z * S), 6, 30) then
                            sendAction("catchCat", {})
                            task.wait(0.35)
                        end
                    elseif active.type == "fetch" then
                        for wId, wData in pairs(LifeData.WARUNGS or {}) do
                            for _, wItem in ipairs(wData.items or {}) do
                                if wItem.id == active.item then
                                    local wPos = getWarungPos(wId)
                                    if wPos and safeWalkTo(wPos, 7, 30) then
                                        sendAction("questBuy", { item = active.item })
                                        task.wait(0.35)
                                    end
                                    break
                                end
                            end
                        end
                    elseif active.type == "deliver" then
                        local map = workspace:FindFirstChild("Map")
                        local town = map and map:FindFirstChild("Town")
                        local spots = town and town:FindFirstChild("Spots")
                        if spots then
                            for _, sp in ipairs(spots:GetChildren()) do
                                if sp:GetAttribute("Kind") == "house" and sp:GetAttribute("Number") == active.door + 7 then
                                    local p = sp:FindFirstChild("Prompt")
                                    if p and safeWalkTo(sp:GetPivot().Position, 6, 30) then
                                        triggerPrompt(p, true)
                                        task.wait(0.35)
                                    end
                                    break
                                end
                            end
                        end
                    end
                end
            end

            -- Auto Buy Town Rare Items
            if S_FLAGS.autoTownRare and snap.shops and snap.shops.shelves and (os.clock() - lastTownRareCheck > 4) then
                lastTownRareCheck = os.clock()
                for storeId, shelf in pairs(snap.shops.shelves) do
                    if type(shelf) == "table" then
                        for itemId, qty in pairs(shelf) do
                            local item = Catalog.BY_ID[itemId]
                            if item and qty > 0 and (item.rarity == "langka" or item.rarity == "sangat_langka") and (snap.level or 1) >= (item.level or 1) then
                                local discPrice = math.floor(item.price * 0.9)
                                if (snap.money or 0) - S_FLAGS.smartReserve >= discPrice then
                                    local stPos = getTownStorePos(storeId)
                                    if stPos and safeWalkTo(stPos, 7, 30) then
                                        sendAction("storeBuy", { store = storeId, item = itemId })
                                        notify("Town Rare Buy", "Bought " .. item.name .. " from " .. storeId)
                                        task.wait(0.4)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        task.wait(0.4)
    end
end)

notify("Warnetopia Hub", "Loaded successfully! All modules ready.")
