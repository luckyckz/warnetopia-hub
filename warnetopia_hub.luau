-- d:\Users\MODERN 14\Documents\GEMINI\warnetopia_hub.luau
-- Warnetopia Hub v4.0: Full WarnetOS, Smart ROI Engine, Anti-Stuck Watchdogs & Ops Mini-HUD

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local LogService = game:GetService("LogService")
local VirtualUser = game:GetService("VirtualUser")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local ActionRemote = Remotes:WaitForChild("Action")
local SnapshotRemote = Remotes:WaitForChild("Snapshot")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local GameConfig = require(Shared:WaitForChild("GameConfig"))
local Layout = require(Shared:WaitForChild("Layout"))
local PlaceLogic = require(Shared:WaitForChild("PlaceLogic"))

local DataFolder = Shared:WaitForChild("Data")
local Catalog = require(DataFolder:WaitForChild("Catalog"))
local Content = require(DataFolder:WaitForChild("Content"))
local LifeData = require(DataFolder:WaitForChild("Life"))
local LifeSpots = require(DataFolder:WaitForChild("LifeSpots"))
local Stores = require(DataFolder:WaitForChild("Stores"))

local S = Config.S or 3.5

-- Reload / cleanup support (Real live-reload + standalone)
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
    if not running then return false end
    if _STATE and _STATE.alive then return _STATE.alive() end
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

-- Always restore 3D rendering on cleanup
onCleanup(function()
    pcall(function() RunService:Set3dRenderingEnabled(true) end)
end)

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

local function fmtMoney(n)
    n = math.floor(tonumber(n) or 0)
    local sign = n < 0 and "-" or ""
    local s = tostring(math.abs(n))
    local out = s:reverse():gsub("(%d%d%d)", "%1."):reverse():gsub("^%.", "")
    return sign .. "Rp " .. out
end

-- Safe movement respecting GameConfig.MOVE_GUARD (~16.38 studs/s) with noclip transit, watchdog & instant cancel
local movingLock = false
local movingLockSince = 0
local walkCancel = false

local function stopWalking()
    walkCancel = true
    movingLock = false
end

local function safeWalkTo(targetPos, stopDist, timeoutSec, abortOnManualInput)
    stopDist = stopDist or 6
    timeoutSec = timeoutSec or 30
    if abortOnManualInput == nil then abortOnManualInput = true end

    local char, hrp, hum = getCharacterParts()
    if not char or not hrp or not hum then return false end
    if hum.SeatPart then
        hum.Sit = false
        task.wait(0.1)
    end
    if (hrp.Position - targetPos).Magnitude <= stopDist then
        return true
    end
    if movingLock then
        if os.clock() - movingLockSince > (timeoutSec + 4) then
            movingLock = false
        else
            return false
        end
    end
    movingLock = true
    movingLockSince = os.clock()
    walkCancel = false

    -- Save original CanCollide states so we restore them cleanly after transit
    local savedCollide = {}
    for _, part in ipairs(char:GetDescendants()) do
        if part:IsA("BasePart") then
            savedCollide[part] = part.CanCollide
        end
    end

    local function restoreChar()
        for part, orig in pairs(savedCollide) do
            if part and part.Parent then
                pcall(function() part.CanCollide = orig end)
            end
        end
        local _, curHrp = getCharacterParts()
        if curHrp then
            pcall(function()
                curHrp.AssemblyLinearVelocity = Vector3.zero
                curHrp.AssemblyAngularVelocity = Vector3.zero
            end)
        end
    end

    local ok = false
    local started = os.clock()
    local speed = math.min(15.6, (GameConfig.PLAYER_SPEED or 3.6) * S * ((GameConfig.MOVE_GUARD and GameConfig.MOVE_GUARD.margin or 1.3) - 0.05))
    local curPos = hrp.Position
    local targetY = math.max(3.1, targetPos.Y + 3.0)

    local noclipConn
    noclipConn = RunService.Stepped:Connect(function()
        if not movingLock or walkCancel or not isAlive() then return end
        pcall(function()
            local c = LocalPlayer.Character
            if c then
                for _, part in ipairs(c:GetDescendants()) do
                    if part:IsA("BasePart") and part.CanCollide then
                        part.CanCollide = false
                    end
                end
            end
        end)
    end)

    local stepConn
    stepConn = RunService.Heartbeat:Connect(function(dt)
        local stepOk = pcall(function()
            if walkCancel or not isAlive() or (os.clock() - started > timeoutSec) then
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
            if curHum.SeatPart then
                curHum.Sit = false
            end
            if abortOnManualInput and curHum.MoveDirection.Magnitude > 0.15 and (os.clock() - started > 0.35) then
                walkCancel = true
                stepConn:Disconnect()
                movingLock = false
                return
            end
            if (curHrp.Position - curPos).Magnitude > 8 then
                curPos = curHrp.Position
            end
            local deltaXZ = Vector3.new(targetPos.X - curPos.X, 0, targetPos.Z - curPos.Z)
            local distXZ = deltaXZ.Magnitude
            if distXZ <= stopDist then
                curPos = Vector3.new(curPos.X, targetY, curPos.Z)
                curHrp.AssemblyLinearVelocity = Vector3.zero
                curHrp.CFrame = CFrame.new(curPos)
                ok = true
                stepConn:Disconnect()
                movingLock = false
                return
            end
            local step = math.min(distXZ, speed * math.min(dt, 0.05))
            local dir = deltaXZ.Unit
            local nextY = curPos.Y + (targetY - curPos.Y) * math.min(1, dt * 6)
            curPos = Vector3.new(curPos.X + dir.X * step, math.max(3.1, nextY), curPos.Z + dir.Z * step)
            curHrp.AssemblyLinearVelocity = Vector3.zero
            curHrp.AssemblyAngularVelocity = Vector3.zero
            curHrp.CFrame = CFrame.lookAt(curPos, Vector3.new(targetPos.X, curPos.Y, targetPos.Z))
        end)
        if not stepOk then
            if stepConn and stepConn.Connected then stepConn:Disconnect() end
            movingLock = false
        end
    end)

    while movingLock and isAlive() and (os.clock() - started <= timeoutSec + 1.5) do
        task.wait(0.05)
    end
    if stepConn and stepConn.Connected then stepConn:Disconnect() end
    if noclipConn and noclipConn.Connected then noclipConn:Disconnect() end
    movingLock = false
    restoreChar()
    return ok
end

onCleanup(stopWalking)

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
            if not walkIfFar then return false end
            if not safeWalkTo(pos, 7, 25) then return false end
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

-- Placement view & failure blacklists
local blockedBuyUntil = {}
local blockedPoseUntil = {}
local blockedSpots = {}
local placeFailCount = {}
local noPoseUntil = {}
local recentBuyAt = {}
local recentBuyByKind = {}
local lastLayoutSig = ""
local lastBuyAttemptId = nil
local lastBuyAttemptAt = 0
local lastPlaceKey = nil
local lastPlaceItemId = nil
local lastPlacePose = nil
local lastPlaceAt = 0

local function poseKey(itemId, pose)
    if not pose then return "" end
    return string.format("%s:%.2f:%.2f:%.2f:%s", tostring(itemId), tonumber(pose.x) or 0, tonumber(pose.z) or 0, tonumber(pose.r) or 0, tostring(pose.p or ""))
end

local function isSpotBlocked(x, z, f)
    local now = os.clock()
    for i = #blockedSpots, 1, -1 do
        local sp = blockedSpots[i]
        if now >= sp.untilAt then
            table.remove(blockedSpots, i)
        elseif sp.f == (f or 1) then
            local dx = x - sp.x
            local dz = z - sp.z
            if (dx * dx + dz * dz) <= 1.56 then -- 1.25 grid radius
                return true
            end
        end
    end
    return false
end

local function recordPlaceFailure()
    if lastPlaceKey and (os.clock() - lastPlaceAt < 2.5) then
        blockedPoseUntil[lastPlaceKey] = os.clock() + 180
        if lastPlacePose and lastPlacePose.x and lastPlacePose.z then
            table.insert(blockedSpots, {
                x = lastPlacePose.x,
                z = lastPlacePose.z,
                f = lastPlacePose.f or 1,
                untilAt = os.clock() + 180,
            })
        end
        if lastPlaceItemId then
            placeFailCount[lastPlaceItemId] = (placeFailCount[lastPlaceItemId] or 0) + 1
            if placeFailCount[lastPlaceItemId] >= 3 then
                noPoseUntil[lastPlaceItemId] = os.clock() + 60
                placeFailCount[lastPlaceItemId] = 0
            end
        end
    end
end

local function markBuyAttempt(id)
    lastBuyAttemptId = id
    lastBuyAttemptAt = os.clock()
    recentBuyAt[id] = os.clock()
    local item = Catalog.BY_ID[id]
    if item and item.kind then
        recentBuyByKind[item.kind] = os.clock()
    end
end

local function markPlaceAttempt(id, pose)
    lastPlaceKey = poseKey(id, pose)
    lastPlaceItemId = id
    lastPlacePose = pose
    lastPlaceAt = os.clock()
end

trackConn(Remotes:WaitForChild("Toast").OnClientEvent, function(data)
    if type(data) == "table" and data.bad then
        if lastBuyAttemptId and (os.clock() - lastBuyAttemptAt < 2.5) then
            blockedBuyUntil[lastBuyAttemptId] = os.clock() + 45
        end
        recordPlaceFailure()
    end
end)

trackConn(Remotes:WaitForChild("PlaceResult").OnClientEvent, function(res)
    if type(res) == "table" and res.ok == false then
        recordPlaceFailure()
    elseif type(res) == "table" and res.ok == true and lastPlaceItemId then
        placeFailCount[lastPlaceItemId] = 0
    end
end)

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

local function findPoseForItem(itemId, view)
    local item = Catalog.BY_ID[itemId]
    if not item or not view then return nil end

    -- Clear stale pose caches whenever room count or placed object count changes
    local objCount = 0
    for _ in pairs(view.objects) do objCount += 1 end
    local snap = getSnap()
    local sig = tostring(#((snap and snap.zones) or {})) .. ":" .. tostring(objCount)
    if sig ~= lastLayoutSig then
        lastLayoutSig = sig
        table.clear(noPoseUntil)
    end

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

    if noPoseUntil[itemId] and os.clock() < noPoseUntil[itemId] then
        return nil
    end

    if item.place == "wall" then
        for _, surf in ipairs(view.surfaces) do
            if view.owned[surf.zid] then
                for c = surf.a + 0.4, surf.b - 0.4, 0.5 do
                    local res = PlaceLogic.wall(item, surf, c, item.mountY or 1.6, view)
                    if res and res.ok and res.pose then
                        local k = poseKey(itemId, res.pose)
                        if not (blockedPoseUntil[k] and os.clock() < blockedPoseUntil[k]) then
                            return res.pose
                        end
                    end
                end
            end
        end
        noPoseUntil[itemId] = os.clock() + 5
        return nil
    end

    local rots = { math.pi / 2, -math.pi / 2, 0, math.pi }
    local checks = 0
    local sampleChair = Catalog.BY_ID.chair_plastic
    for _, zId in ipairs((snap and snap.zones) or { "A" }) do
        local z = Content.ZONE_BY_ID[zId]
        if z and not z.outdoor then
            local f = z.floor or 1
            -- Scan from back wall toward front so items hug walls & leave entrance aisle clear
            for zc = z.z1 - 0.5, z.z0 + 0.5, -0.5 do
                for x = z.x1 - 0.5, z.x0 + 0.5, -0.5 do
                    -- Extra entrance-lane buffer on Floor 1 to prevent errPath ("Jalur pelanggan akan tertutup!")
                    local nearLane = (f == 1 and x < 2.85 and zc < 5.65)
                    if not nearLane and not isSpotBlocked(x, zc, f) then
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
                                    if item.kind == "desk" and sampleChair then
                                        local fakeDesk = { id = itemId, x = x, z = zc, r = r, f = f, uid = "__cand__" }
                                        local seatOk = PlaceLogic.socket(sampleChair, fakeDesk, view)
                                        if not (seatOk and seatOk.ok) then
                                            ok = false
                                        end
                                    end
                                    if ok then
                                        return candPose
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    noPoseUntil[itemId] = os.clock() + 10
    return nil
end

-- Catalog helpers
local function isOsShopBuyable(id, item, snap)
    if not item or not item.price or item.price <= 0 then return false end
    if item.town or item.retired or item.secret or item.showcase or item.needsHome or item.exclusive then return false end
    if Catalog.isMahakarya and Catalog.isMahakarya(id) then return false end
    if item.plus and not (snap and snap.plus) then return false end
    if item.vip and not (snap and snap.vip) then return false end
    if blockedBuyUntil[id] and os.clock() < blockedBuyUntil[id] then return false end
    return true
end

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

local function totalDailyBills(snap)
    local b = snap and snap.bills
    if not b then return 0 end
    return (b.rent or 0) + (b.power or 0) + (b.internet or 0) + (b.salaries or 0)
end

local function todayIncomeTotal(snap)
    local inc = snap and snap.today and snap.today.income
    if not inc then return 0 end
    return (inc.billing or 0) + (inc.food or 0) + (inc.tip or 0) + (inc.ads or 0) + (inc.other or 0)
end

-- State flags
local S_FLAGS = {
    kaitunMode = false,
    autoOpen = false,
    autoDayContinue = true,
    autoOfflineClaim = true,
    autoServeQueue = false,
    autoResolveComplaints = true,
    priorityHours = true,
    minCustomerHours = 2,
    rejectLowHours = false,
    vipSeatRouting = true,
    autoFairPrice = false,
    pricingMode = "Fair (100%)",
    autoClean = false,
    autoRepair = false,
    autoCookDeliver = false,
    autoRestock = false,
    restockThreshold = 6,
    instantPrompt = false,

    -- Smart Progression & Profit Guard
    smartEnabled = false,
    smartMode = "Balanced Profit",
    smartReserve = 120000,
    strictSalaryGuard = true,
    skipStaffWhenAuto = true,
    autoFireUnprofitable = false,
    smartPlaceInv = true,
    smartInternet = true,
    smartLicenses = true,
    smartStaff = false,
    smartComplete = true,
    smartUpgrade = true,
    smartExpandDesks = true,
    smartExpandRooms = true,
    smartAppliances = true,
    smartSellJunk = false,

    -- Missions & Stars
    autoMissions = false,
    autoStars = false,
    targetStars = 4.2,

    -- Town, Buffs & Shops
    autoTownRare = false,
    autoCards = false,
    autoGifts = false,
    autoQuests = false,
    autoByteCraft = false,
    autoWarungBuffs = false,
    warungBuffChoice = "XP +30% (Nasi Rendang)",
    autoHomeOpen = false,

    -- Performance & Visuals
    showOpsBar = true,
    noTexture = false,
    disable3DRender = false,
    hideCrowds = false,
    fpsCap = 60,
    espLife = false,
    espTasks = false,
    walkSpeed = 12.6,
    antiAfk = true,
}

-- Load Rayfield Gen2
local Rayfield = loadstring(game:HttpGet("https://sirius.menu/gen2"))()
local window = Rayfield:CreateWindow({
    name = "Warnetopia Hub",
    subtitle = "v4.0 | WarnetOS, Smart ROI & Ops HUD",
    sidebarLayout = true,
    configuration = {
        autoSave = true,
        autoLoad = true,
        folderName = "WarnetopiaHub",
        fileName = "config_v2",
    },
})

onCleanup(function()
    pcall(function() window:Save() end)
    pcall(function() window:Unload() end)
end)

local function notify(title, content)
    pcall(function()
        window:Notify({ title = title, content = content })
    end)
end

-- Viewport-clamped window helper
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
                if f and f:IsA("GuiObject") then return f end
            end
        end
        return nil
    end)
    if ok and res then cachedRayfieldFrame = res end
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

-- =========================================================
-- FLOATING OPS MINI-HUD (Deep Slate #0D1117 + Deep Teal #0F766E)
-- =========================================================
local lastSmartSummary = "Idle"
local opsBarGui, opsKaitunBtn, opsDot, opsCashLbl, opsRepLbl, opsGoalLbl, opsQueueLbl, opsHubBtn
local kaitunToggleRef = nil

local function buildOpsBar()
    if setthreadidentity then pcall(setthreadidentity, 8) end
    local ok = pcall(function()
        local parent = (gethui and gethui()) or game:GetService("CoreGui")
        local existing = parent:FindFirstChild("WHUB_OPS_BAR")
        if existing then existing:Destroy() end

        opsBarGui = Instance.new("ScreenGui")
        opsBarGui.Name = "WHUB_OPS_BAR"
        opsBarGui.ResetOnSpawn = false
        opsBarGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
        opsBarGui.Parent = parent

        local bar = Instance.new("Frame")
        bar.Name = "Bar"
        bar.AnchorPoint = Vector2.new(0.5, 0)
        bar.Position = UDim2.new(0.5, 0, 0, 12)
        bar.Size = UDim2.fromOffset(620, 38)
        bar.BackgroundColor3 = Color3.fromRGB(13, 17, 23) -- #0D1117
        bar.BorderSizePixel = 0
        bar.Active = true
        bar.Parent = opsBarGui

        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 8)
        corner.Parent = bar

        local stroke = Instance.new("UIStroke")
        stroke.Color = Color3.fromRGB(30, 41, 59) -- #1E293B
        stroke.Thickness = 1
        stroke.Parent = bar

        local pad = Instance.new("UIPadding")
        pad.PaddingLeft = UDim.new(0, 10)
        pad.PaddingRight = UDim.new(0, 8)
        pad.Parent = bar

        local layout = Instance.new("UIListLayout")
        layout.FillDirection = Enum.FillDirection.Horizontal
        layout.VerticalAlignment = Enum.VerticalAlignment.Center
        layout.Padding = UDim.new(0, 10)
        layout.SortOrder = Enum.SortOrder.LayoutOrder
        layout.Parent = bar

        -- 1. Clickable Kaitun status button (real state indicator dot + text)
        opsKaitunBtn = Instance.new("TextButton")
        opsKaitunBtn.LayoutOrder = 1
        opsKaitunBtn.Size = UDim2.fromOffset(106, 26)
        opsKaitunBtn.BackgroundColor3 = Color3.fromRGB(21, 27, 35) -- #151B23
        opsKaitunBtn.Text = "   KAITUN OFF"
        opsKaitunBtn.TextColor3 = Color3.fromRGB(241, 245, 249) -- #F1F5F9
        opsKaitunBtn.Font = Enum.Font.GothamBold
        opsKaitunBtn.TextSize = 11
        opsKaitunBtn.AutoButtonColor = true
        opsKaitunBtn.Parent = bar
        Instance.new("UICorner", opsKaitunBtn).CornerRadius = UDim.new(0, 6)
        local kbStroke = Instance.new("UIStroke", opsKaitunBtn)
        kbStroke.Color = Color3.fromRGB(51, 65, 85)
        kbStroke.Thickness = 1

        opsDot = Instance.new("Frame")
        opsDot.AnchorPoint = Vector2.new(0, 0.5)
        opsDot.Position = UDim2.new(0, 8, 0.5, 0)
        opsDot.Size = UDim2.fromOffset(7, 7)
        opsDot.BackgroundColor3 = Color3.fromRGB(100, 116, 139) -- Slate when OFF
        opsDot.BorderSizePixel = 0
        opsDot.Parent = opsKaitunBtn
        Instance.new("UICorner", opsDot).CornerRadius = UDim.new(1, 0)

        opsKaitunBtn.MouseButton1Click:Connect(function()
            local nextVal = not S_FLAGS.kaitunMode
            S_FLAGS.kaitunMode = nextVal
            if kaitunToggleRef and kaitunToggleRef.Set then
                pcall(function() kaitunToggleRef:Set(nextVal) end)
            end
        end)

        local function makeMetric(order, width, color)
            local lbl = Instance.new("TextLabel")
            lbl.LayoutOrder = order
            lbl.Size = UDim2.fromOffset(width, 26)
            lbl.BackgroundTransparency = 1
            lbl.TextXAlignment = Enum.TextXAlignment.Left
            lbl.TextTruncate = Enum.TextTruncate.AtEnd
            lbl.Font = Enum.Font.GothamMedium
            lbl.TextSize = 12
            lbl.TextColor3 = color
            lbl.Text = "..."
            lbl.Parent = bar
            return lbl
        end

        opsCashLbl = makeMetric(2, 108, Color3.fromRGB(241, 245, 249))
        opsRepLbl = makeMetric(3, 56, Color3.fromRGB(245, 158, 11)) -- Amber #F59E0B
        opsQueueLbl = makeMetric(4, 58, Color3.fromRGB(148, 163, 184)) -- #94A3B8
        opsGoalLbl = makeMetric(5, 176, Color3.fromRGB(148, 163, 184))

        -- Toggle main Hub visibility button (Deep Teal #0F766E)
        opsHubBtn = Instance.new("TextButton")
        opsHubBtn.LayoutOrder = 6
        opsHubBtn.Size = UDim2.fromOffset(64, 26)
        opsHubBtn.BackgroundColor3 = Color3.fromRGB(15, 118, 110) -- #0F766E
        opsHubBtn.Text = "Hub"
        opsHubBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
        opsHubBtn.Font = Enum.Font.GothamBold
        opsHubBtn.TextSize = 11
        opsHubBtn.AutoButtonColor = true
        opsHubBtn.Parent = bar
        Instance.new("UICorner", opsHubBtn).CornerRadius = UDim.new(0, 6)

        opsHubBtn.MouseButton1Click:Connect(function()
            local f = getRayfieldFrame()
            if f then
                f.Visible = not f.Visible
                if f.Visible then clampWindow(false) end
            end
        end)

        -- Smooth drag support on the Ops Bar
        local dragging, dragStart, startPos
        bar.InputBegan:Connect(function(inp)
            if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
                dragging = true
                dragStart = inp.Position
                startPos = bar.Position
            end
        end)
        trackConn(UserInputService.InputChanged, function(inp)
            if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
                local delta = inp.Position - dragStart
                bar.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
            end
        end)
        trackConn(UserInputService.InputEnded, function(inp)
            if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
                dragging = false
            end
        end)
    end)
    return ok
end

buildOpsBar()
onCleanup(function()
    if opsBarGui and opsBarGui.Parent then
        pcall(function() opsBarGui:Destroy() end)
    end
end)

local function updateOpsBar(snap)
    if not opsBarGui then return end
    pcall(function()
        opsBarGui.Enabled = S_FLAGS.showOpsBar
        if not S_FLAGS.showOpsBar then return end
        local kOn = S_FLAGS.kaitunMode
        opsKaitunBtn.Text = kOn and "   KAITUN ON" or "   KAITUN OFF"
        opsDot.BackgroundColor3 = kOn and Color3.fromRGB(16, 185, 129) or Color3.fromRGB(100, 116, 139)
        opsKaitunBtn.BackgroundColor3 = kOn and Color3.fromRGB(15, 68, 63) or Color3.fromRGB(21, 27, 35)
        if snap then
            opsCashLbl.Text = fmtMoney(snap.money or 0)
            opsRepLbl.Text = string.format("%.1f/5", snap.rep or 0)
            opsQueueLbl.Text = "Q: " .. tostring(#(snap.queue or {}))
            opsGoalLbl.Text = lastSmartSummary
        else
            opsCashLbl.Text = "Loading..."
            opsGoalLbl.Text = "Menunggu snapshot"
        end
    end)
end

-- =========================================================
-- TAB 1: BERANDA & KAITUN
-- =========================================================
local tabHome = window:CreateTab({ name = "Beranda" })

local statsRow1 = tabHome:CreateGroup({ direction = "Horizontal" })
local statMoney = statsRow1:CreateStat({ name = "Cash", prefix = "Rp ", value = 0, compact = true })
local statRep = statsRow1:CreateStat({ name = "Rating", suffix = "★", value = 0, compact = true })

local statsRow2 = tabHome:CreateGroup({ direction = "Horizontal" })
local statStations = statsRow2:CreateStat({ name = "Stations", value = 0, compact = true })
local statSessions = statsRow2:CreateStat({ name = "Sessions", value = 0, compact = true })

local xpBar = tabHome:CreateProgress({
    name = "Level Progress",
    range = { 0, 100 },
    value = 0,
    text = "Lv 1",
})

local financeBar = tabHome:CreateProgress({
    name = "Daily Revenue vs Bills",
    range = { 0, 100 },
    value = 0,
    text = "Waiting...",
})

local statusText = tabHome:CreateText({
    name = "Warnet Live Status",
    text = "Waiting for snapshot...",
})

tabHome:CreateSection({ name = "Kaitun Mode (Full AFK Autopilot)" })

local kaitunToggle = tabHome:CreateToggle({
    name = "Enable Kaitun Mode",
    description = "Full hands-free AFK: opens shop, serves, prices fairly, cleans, repairs, cooks, progresses ROI & stars without going negative.",
    flag = "KaitunMode",
    value = false,
    callback = function(v)
        S_FLAGS.kaitunMode = v
        if v then
            notify("Kaitun Active", "Full profit-safe AFK autopilot running.")
        end
    end,
})
kaitunToggleRef = kaitunToggle

tabHome:CreateToggle({
    name = "Tampilkan Ops Mini-HUD",
    description = "Bar ringkas draggable di atas layar: toggle Kaitun 1-klik, Cash, Rating, Queue, dan target Smart Engine.",
    flag = "ShowOpsBar",
    value = true,
    callback = function(v)
        S_FLAGS.showOpsBar = v
        if opsBarGui then pcall(function() opsBarGui.Enabled = v end) end
    end,
})

tabHome:CreateSection({ name = "Quick Controls" })

local btnRow1 = tabHome:CreateGroup({ direction = "Horizontal" })
btnRow1:CreateButton({
    name = "Open / Close Warnet",
    callback = function()
        local snap = getSnap()
        if snap then sendAction("setOpen", { open = not snap.open }) end
    end,
})
btnRow1:CreateButton({
    name = "Open WarnetOS",
    callback = function()
        local w = findWindowsRef()
        if w and w.openOS then w:openOS() else sendAction("openOS", {}) end
    end,
})

local btnRow2 = tabHome:CreateGroup({ direction = "Horizontal" })
btnRow2:CreateButton({
    name = "Claim Group Reward",
    callback = function()
        sendAction("groupClaim", { status = "Joined" })
        notify("Group Reward", "Sent groupClaim.")
    end,
})
btnRow2:CreateButton({
    name = "Save Now",
    callback = function()
        sendAction("saveNow", {})
        notify("Saved", "Requested server save.")
    end,
})

local utilRow = tabHome:CreateGroup({ direction = "Horizontal" })
utilRow:CreateButton({
    name = "Save Config",
    callback = function()
        pcall(function() window:Save() end)
        notify("Config Saved", "Saved current hub settings to WarnetopiaHub/config_v2.")
    end,
})
utilRow:CreateButton({
    name = "Center UI",
    callback = function() clampWindow(true) end,
})
utilRow:CreateButton({
    name = "Stop Walking",
    callback = function()
        stopWalking()
        notify("Stopped", "Cancelled active movement.")
    end,
})

-- =========================================================
-- TAB 2: SMART AUTO (PROFIT-SAFE)
-- =========================================================
local tabSmart = window:CreateTab({ name = "Smart Auto" })

local smartLogText = tabSmart:CreateText({
    name = "Smart Engine Decision",
    text = "Idle. Profit guard active.",
})

local smartConsole = tabSmart:CreateConsole({
    name = "Progression Log",
    height = 95,
    follow = true,
    maxLines = 40,
})

local logActivityFn = nil
local function logSmart(msg)
    pcall(function() smartLogText:Set(msg) end)
    pcall(function() smartConsole:Append(os.date("%H:%M:%S ") .. msg) end)
    if logActivityFn then
        pcall(logActivityFn, "[SMART] " .. msg)
    end
end

tabSmart:CreateToggle({
    name = "Enable Smart Progression",
    description = "ROI-driven upgrades, expansion, and profit guard.",
    flag = "SmartEnabled",
    value = false,
    callback = function(v) S_FLAGS.smartEnabled = v end,
})

tabSmart:CreateDropdown({
    name = "Progression Strategy",
    options = { "Balanced Profit", "Max Stars (4-5★)", "Fast Expand (Desks & Rooms)" },
    value = "Balanced Profit",
    flag = "SmartMode",
    callback = function(v) S_FLAGS.smartMode = v end,
})

tabSmart:CreateSlider({
    name = "Cash Reserve Floor (x1,000 Rp)",
    description = "Always keeps at least max(Reserve, 1.5x daily bills) so cash never goes negative.",
    range = { 0, 5000 },
    increment = 25,
    value = 120,
    suffix = "k",
    flag = "SmartReserve",
    callback = function(v) S_FLAGS.smartReserve = v * 1000 end,
})

tabSmart:CreateSection({ name = "Salary & Anti-Boncos Guard" })

tabSmart:CreateToggle({
    name = "Strict Salary Guard (Anti-Negative Cash)",
    description = "Blocks hiring staff unless revenue > 3x total bills + safe cash cushion.",
    flag = "StrictSalaryGuard",
    value = true,
    callback = function(v) S_FLAGS.strictSalaryGuard = v end,
})

tabSmart:CreateToggle({
    name = "Skip Staff Covered by Auto Farm",
    description = "Does not waste salary on Cleaner/Tech/Cashier/Waiter when script handles those tasks.",
    flag = "SkipStaffWhenAuto",
    value = true,
    callback = function(v) S_FLAGS.skipStaffWhenAuto = v end,
})

tabSmart:CreateToggle({
    name = "Auto Fire Unprofitable Staff",
    description = "Automatically fires staff if daily bills threaten cash balance.",
    flag = "AutoFireUnprofitable",
    value = false,
    callback = function(v) S_FLAGS.autoFireUnprofitable = v end,
})

tabSmart:CreateToggle({
    name = "Auto Hire Staff (Only When Profitable)",
    flag = "SmartStaff",
    value = false,
    callback = function(v) S_FLAGS.smartStaff = v end,
})

tabSmart:CreateButton({
    name = "Fire All Staff Now (Stop Salary Drain)",
    callback = function()
        local snap = getSnap()
        if not snap or not snap.staff or #snap.staff == 0 then
            notify("Staff", "No staff hired.")
            return
        end
        local count = #snap.staff
        for _, st in ipairs(snap.staff) do
            sendAction("fire", { uid = st.uid })
        end
        logSmart("Fired " .. count .. " staff to save " .. fmtMoney(snap.bills and snap.bills.salaries or 0) .. "/day")
        notify("Staff Fired", "Fired " .. count .. " staff.")
    end,
})

tabSmart:CreateSection({ name = "Upgrade & Expansion Toggles" })

tabSmart:CreateToggle({ name = "Auto Place & Swap Better Inventory", flag = "SmartPlaceInv", value = true, callback = function(v) S_FLAGS.smartPlaceInv = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Station Hardware (ROI Order)", flag = "SmartUpgrade", value = true, callback = function(v) S_FLAGS.smartUpgrade = v end })
tabSmart:CreateToggle({ name = "Auto Complete Incomplete Stations", flag = "SmartComplete", value = true, callback = function(v) S_FLAGS.smartComplete = v end })
tabSmart:CreateToggle({ name = "Auto Build New Stations (Auto Perbesar)", flag = "SmartExpandDesks", value = true, callback = function(v) S_FLAGS.smartExpandDesks = v end })
tabSmart:CreateToggle({ name = "Auto Expand Rooms (Buka Ruangan)", flag = "SmartExpandRooms", value = true, callback = function(v) S_FLAGS.smartExpandRooms = v end })
tabSmart:CreateToggle({ name = "Auto Buy Appliances / AC / Bin / Arcade", flag = "SmartAppliances", value = true, callback = function(v) S_FLAGS.smartAppliances = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Internet (When Near Cap)", flag = "SmartInternet", value = true, callback = function(v) S_FLAGS.smartInternet = v end })
tabSmart:CreateToggle({ name = "Auto Buy Licenses (Matched to Tier)", flag = "SmartLicenses", value = true, callback = function(v) S_FLAGS.smartLicenses = v end })
tabSmart:CreateToggle({ name = "Auto Sell Common Unused Parts", flag = "SmartSellJunk", value = false, callback = function(v) S_FLAGS.smartSellJunk = v end })

-- Smart Progression Engine v4.0 (True ROI, Anti-Boncos, Anti-Stuck Watchdog)
local lastSmartAction = 0
local smartBusy = false
local smartBusySince = 0

local function effectiveReserve(snap)
    local bills = totalDailyBills(snap)
    return math.max(S_FLAGS.smartReserve, math.floor(bills * 1.5))
end

local function isStaffUseful(roleId)
    if not S_FLAGS.skipStaffWhenAuto then return true end
    local autoActive = S_FLAGS.kaitunMode
    if roleId == "cashier" and (autoActive or S_FLAGS.autoServeQueue) then return false end
    if roleId == "cleaner" and (autoActive or S_FLAGS.autoClean) then return false end
    if roleId == "tech" and (autoActive or S_FLAGS.autoRepair) then return false end
    if roleId == "waiter" and (autoActive or S_FLAGS.autoCookDeliver) then return false end
    return true
end

local function runSmartStepInner(snap, view)
    local level = snap.level or 1
    local money = snap.money or 0
    local reserve = effectiveReserve(snap)
    local spendable = math.max(0, money - reserve)
    local bills = totalDailyBills(snap)
    local income = todayIncomeTotal(snap)

    local function act(label, fn)
        lastSmartAction = os.clock()
        lastSmartSummary = label
        logSmart(label)
        fn()
        return true
    end

    local function saving(label, needCost)
        lastSmartAction = os.clock()
        local pct = needCost > 0 and math.clamp(math.floor((spendable / needCost) * 100), 0, 99) or 0
        lastSmartSummary = string.format("%s (%d%%)", label, pct)
        pcall(function()
            smartLogText:Set(string.format(
                "Target: %s (%d%% | %s / %s spendable | Cash %s - Reserve %s)",
                label, pct, fmtMoney(spendable), fmtMoney(needCost), fmtMoney(money), fmtMoney(reserve)
            ))
        end)
        return false
    end

    -- 0. Anti-Boncos: Fire unprofitable/redundant staff
    if S_FLAGS.autoFireUnprofitable and snap.staff and #snap.staff > 0 then
        local salaries = snap.bills and snap.bills.salaries or 0
        local bleeding = (money < reserve and salaries > 0) or (salaries > income and bills > money * 0.6)
        for _, st in ipairs(snap.staff) do
            if bleeding or not isStaffUseful(st.role) then
                return act("Fire staff: " .. st.name .. " (" .. st.role .. ")", function()
                    sendAction("fire", { uid = st.uid })
                end)
            end
        end
    end

    -- 1. Place & swap items already in inventory (sorted HIGHEST-TIER first!)
    if S_FLAGS.smartPlaceInv and snap.inventory then
        local sortedInv = {}
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                if item then
                    table.insert(sortedInv, { id = itemId, qty = qty, item = item, score = itemScore(item) })
                end
            end
        end
        table.sort(sortedInv, function(a, b) return a.score > b.score end)

        -- 1a. Mount socket/seat items onto empty sockets first
        for _, entry in ipairs(sortedInv) do
            local itemId, item = entry.id, entry.item
            if item.place == "socket" or item.kind == "seat" then
                local pose = findPoseForItem(itemId, view)
                if pose then
                    return act("Place from bag: " .. item.name, function()
                        markPlaceAttempt(itemId, pose)
                        sendAction("place", { item = itemId, pose = pose })
                    end)
                end
            end
        end

        -- 1b. Swap better socket/seat items in bag onto existing idle desks (weakest desk first)
        for _, entry in ipairs(sortedInv) do
            local itemId, invItem = entry.id, entry.item
            if invItem.place == "socket" or invItem.kind == "seat" then
                local sockName = Catalog.SOCKET_OF_KIND[invItem.kind]
                if sockName then
                    local bestSwap = nil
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
                                if not bestSwap or itemScore(curItem) < itemScore(bestSwap.curItem) then
                                    bestSwap = { rec = rec, curItem = curItem }
                                end
                            end
                        end
                    end
                    if bestSwap then
                        local rec, curItem = bestSwap.rec, bestSwap.curItem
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

        -- 1c. Place floor/wall items from bag
        for _, entry in ipairs(sortedInv) do
            local itemId, item = entry.id, entry.item
            if item.place ~= "stock" and item.place ~= "fixed" and item.place ~= "socket" and item.kind ~= "seat" then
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

    -- Precompute counts, active stations & average stars
    local placedCounts = {}
    local deskCount = 0
    for _, rec in pairs(view.objects) do
        placedCounts[rec.id] = (placedCounts[rec.id] or 0) + 1
        local def = Catalog.BY_ID[rec.id]
        if def and def.kind == "desk" then deskCount += 1 end
    end
    local activePcs, activeTotal, starSum = 0, 0, 0
    for _, st in ipairs(snap.stations or {}) do
        if st.complete then
            activeTotal += 1
            starSum += (st.stars or 1)
            if st.mode == "pc" then activePcs += 1 end
        end
    end
    local avgStationStars = activeTotal > 0 and (starSum / activeTotal) or 1
    local curPlan = Content.PLAN_BY_ID[snap.internet]
    local curCap = curPlan and curPlan.cap or 4

    -- Track which part kinds are currently needed by incomplete desks
    local missingDeskKinds = {}
    for _, rec in pairs(view.objects) do
        local def = Catalog.BY_ID[rec.id]
        if def and def.kind == "desk" and not view.busy[rec.uid] then
            local mode = PlaceLogic.stationMode(rec, view)
            local neededKinds = (mode == "console" or def.consoleOnly)
                and { "unit_console", "display", "seat" }
                or { "unit_pc", "display", "keyboard", "mouse", "seat" }
            for _, nk in ipairs(neededKinds) do
                local sockName = Catalog.SOCKET_OF_KIND[nk]
                if sockName and not PlaceLogic.childOf(rec, sockName, view) then
                    missingDeskKinds[nk] = true
                end
            end
        end
    end

    -- 1d. Sell leftover obsolete/unused common parts if enabled (never sell needed kinds)
    if S_FLAGS.smartSellJunk and snap.inventory then
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                local recent = recentBuyAt[itemId] and (os.clock() - recentBuyAt[itemId] < 6)
                if item and item.price and item.price > 0 and item.place ~= "stock" and not item.rarity and not item.secret and not item.showcase and not (Catalog.isMahakarya and Catalog.isMahakarya(itemId)) and not recent and not missingDeskKinds[item.kind] then
                    return act("Sell unused bag item: " .. item.name .. " x" .. qty, function()
                        sendAction("sellBag", { id = itemId, qty = qty })
                    end)
                end
            end
        end
    end

    -- 2. Complete any incomplete stations (skip if in bag/recent; at Lv 5+ with >=4 active stations prefer mid/high tier over obsolete tier-1!)
    if S_FLAGS.smartComplete then
        local bagHasKind = {}
        for invId, qty in pairs(snap.inventory or {}) do
            if qty > 0 then
                local it = Catalog.BY_ID[invId]
                if it and it.kind then bagHasKind[it.kind] = true end
            end
        end
        for _, rec in pairs(view.objects) do
            local def = Catalog.BY_ID[rec.id]
            if def and def.kind == "desk" and not view.busy[rec.uid] then
                local mode = PlaceLogic.stationMode(rec, view)
                local neededKinds = (mode == "console" or def.consoleOnly)
                    and { "unit_console", "display", "seat" }
                    or { "unit_pc", "display", "keyboard", "mouse", "seat" }
                for _, nk in ipairs(neededKinds) do
                    local sockName = Catalog.SOCKET_OF_KIND[nk]
                    if sockName and not PlaceLogic.childOf(rec, sockName, view) then
                        local recentKind = recentBuyByKind[nk] and (os.clock() - recentBuyByKind[nk] < 3.5)
                        if not bagHasKind[nk] and not recentKind then
                            local candidates = getUnlockedByKind(nk, level, snap)
                            local validCands = {}
                            for _, cand in ipairs(candidates) do
                                local okSocket = PlaceLogic.socket(cand, rec, view)
                                if okSocket and okSocket.ok then
                                    table.insert(validCands, cand)
                                end
                            end
                            if #validCands > 0 then
                                -- Avoid buying tier-1 junk at Lv 5+ if a tier>=2 part is unlocked & reasonably reachable
                                local preferMinTier = (level >= 5 and activeTotal >= 4 and (validCands[1].tier or 1) >= 2) and 2 or 1
                                local chosen = nil
                                for _, cand in ipairs(validCands) do
                                    if (cand.tier or 1) >= preferMinTier and spendable >= cand.price then
                                        chosen = cand
                                        break
                                    end
                                end
                                if chosen then
                                    return act("Complete Desk: buy " .. chosen.name, function()
                                        markBuyAttempt(chosen.id)
                                        sendAction("buy", { id = chosen.id })
                                    end)
                                end
                                -- Pick cheapest candidate meeting preferMinTier to save for
                                local saveTarget = validCands[#validCands]
                                for i = #validCands, 1, -1 do
                                    if (validCands[i].tier or 1) >= preferMinTier then
                                        saveTarget = validCands[i]
                                        break
                                    end
                                end
                                return saving("Complete Desk (" .. saveTarget.name .. ")", saveTarget.price)
                            end
                        end
                    end
                end
            end
        end
    end

    -- 3. GOAL: Proactive Internet Upgrade (when activePcs >= curCap OR busyPc >= curCap - 1 and affordable)
    if S_FLAGS.smartInternet and snap.internet then
        local needNetNow = (activePcs >= curCap) or ((snap.busyPc or 0) >= curCap)
        local nearNetCap = ((snap.busyPc or 0) >= math.max(1, curCap - 1))
        if needNetNow or nearNetCap then
            for _, plan in ipairs(Content.INTERNET_PLANS) do
                if plan.cap > curCap and level >= (plan.level or 1) then
                    if (not plan.floor or (GameConfig.floorOpen(plan.floor) and (plan.floor ~= 2 or view.owned.F))) then
                        if spendable >= (plan.install or 0) then
                            return act("Upgrade Internet -> " .. plan.name, function()
                                sendAction("plan", { id = plan.id })
                            end)
                        elseif needNetNow then
                            return saving("Internet " .. plan.name, plan.install or 0)
                        end
                    end
                end
            end
        end
    end

    -- 4. GOAL: Trash Bin & AC 1 PK (eliminates whyTrash & whyHot rating penalties)
    if S_FLAGS.smartAppliances then
        if (placedCounts.trash_bin or 0) == 0 and (snap.inventory.trash_bin or 0) == 0 and not (recentBuyAt.trash_bin and os.clock() - recentBuyAt.trash_bin < 5) then
            local bin = Catalog.BY_ID.trash_bin
            if bin and isOsShopBuyable("trash_bin", bin, snap) and findPoseForItem("trash_bin", view) then
                if spendable >= bin.price then
                    return act("Buy Trash Bin", function()
                        markBuyAttempt("trash_bin")
                        sendAction("buy", { id = "trash_bin" })
                    end)
                else
                    return saving(bin.name, bin.price)
                end
            end
        end

        if level >= 3 and (placedCounts.ac_unit or 0) == 0 and (snap.inventory.ac_unit or 0) == 0 and not (recentBuyAt.ac_unit and os.clock() - recentBuyAt.ac_unit < 6) then
            local ac = Catalog.BY_ID.ac_unit
            if ac and isOsShopBuyable("ac_unit", ac, snap) and findPoseForItem("ac_unit", view) then
                if spendable >= ac.price then
                    return act("Buy AC 1 PK (Hilangkan komplain panas)", function()
                        markBuyAttempt("ac_unit")
                        sendAction("buy", { id = "ac_unit" })
                    end)
                else
                    return saving(ac.name .. " (Rating Boost)", ac.price)
                end
            end
        end
    end

    -- 4b. Quick Cheap License Boost (buy affordable tier-matched licenses <= 30% of spendable to maximize traffic)
    if S_FLAGS.smartLicenses and spendable > 50000 then
        local ownedLic = {}
        for _, id in ipairs(snap.licenses or {}) do ownedLic[id] = true end
        local bestBest = (snap.appeal and snap.appeal.best) or {}
        local quickGame = nil
        for _, g in ipairs(Content.GAMES or {}) do
            local tierOk = (g.minTier or 1) <= (bestBest[g.platform] or 1)
            if not ownedLic[g.id] and tierOk and level >= (g.level or 1) and (g.price or 0) <= spendable * 0.30 then
                if not quickGame or (g.pop or 0) > (quickGame.pop or 0) then
                    quickGame = g
                end
            end
        end
        if quickGame then
            return act("Buy License: " .. quickGame.name, function()
                sendAction("license", { id = quickGame.id })
            end)
        end
    end

    -- 5. GOAL: Mission m9 (console) / m12 (PC Sultan)
    if (S_FLAGS.autoMissions or S_FLAGS.kaitunMode) and snap.mission then
        local mid = snap.mission.id
        if mid == "m9" then
            local hasConsole = false
            for _, st in ipairs(snap.stations or {}) do
                if st.mode == "console" then hasConsole = true break end
            end
            if not hasConsole then
                local cDesk = Catalog.BY_ID.desk_console or Catalog.BY_ID.desk_basic
                if cDesk and isOsShopBuyable(cDesk.id, cDesk, snap) and findPoseForItem(cDesk.id, view) then
                    if spendable >= cDesk.price + 200000 then
                        return act("Mission m9: buy console desk " .. cDesk.name, function()
                            markBuyAttempt(cDesk.id)
                            sendAction("buy", { id = cDesk.id })
                        end)
                    else
                        return saving("Mission m9 Console Setup", cDesk.price + 200000)
                    end
                end
            end
        elseif mid == "m12" then
            local ultra = Catalog.BY_ID.case_ultra
            if ultra and level >= (ultra.level or 8) and isOsShopBuyable("case_ultra", ultra, snap) then
                if spendable >= ultra.price then
                    return act("Mission m12: buy PC Sultan", function()
                        markBuyAttempt("case_ultra")
                        sendAction("buy", { id = "case_ultra" })
                    end)
                else
                    return saving("Mission m12: PC Sultan", ultra.price)
                end
            end
        end
    end

    -- 6. GOAL: Expand Rooms (only hold cash before upgrades if avgStationStars >= 2.5 or Fast Expand)
    local hasDeskSpace = S_FLAGS.smartExpandDesks and findPoseForItem("desk_basic", view) ~= nil
    if S_FLAGS.smartExpandRooms then
        local nextRoom = nil
        for _, z in ipairs(Content.ZONES) do
            if not view.owned[z.id] and (z.price or 0) > 0 and level >= (z.level or 1) and GameConfig.floorOpen(z.floor or 1) then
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
                if canBuy then
                    nextRoom = z
                    break
                end
            end
        end
        if nextRoom then
            local wantRoomNow = (spendable >= nextRoom.price)
                or (S_FLAGS.smartMode == "Fast Expand (Desks & Rooms)" and deskCount >= 6)
                or (not hasDeskSpace and avgStationStars >= 2.5)
            if wantRoomNow then
                if spendable >= nextRoom.price then
                    return act("Expand Room: " .. (nextRoom.buyName or nextRoom.name), function()
                        sendAction("buyRoom", { zone = nextRoom.id })
                    end)
                else
                    return saving("Room: " .. (nextRoom.buyName or nextRoom.name), nextRoom.price)
                end
            end
        end
    end

    -- 7 & 8. GOAL: True ROI-Weighted Hardware Upgrades vs Expand New Stations
    local function tryExpandStation()
        if not (S_FLAGS.smartExpandDesks and hasDeskSpace and activePcs < curCap) then return nil end
        local desks = getUnlockedByKind("desk", level, snap)
        local chosenDesk = Catalog.BY_ID.desk_basic
        if S_FLAGS.smartMode == "Max Stars (4-5★)" then
            for _, d in ipairs(desks) do
                if not d.consoleOnly and isOsShopBuyable(d.id, d, snap) then
                    chosenDesk = d
                    break
                end
            end
        end
        if chosenDesk then
            local needTotal = chosenDesk.price + 245000
            if spendable >= needTotal then
                return function()
                    return act("Expand Station: buy " .. chosenDesk.name, function()
                        markBuyAttempt(chosenDesk.id)
                        sendAction("buy", { id = chosenDesk.id })
                    end)
                end
            elseif S_FLAGS.smartMode == "Fast Expand (Desks & Rooms)" or deskCount < 5 then
                return function()
                    return saving("New Station (" .. chosenDesk.name .. ")", needTotal)
                end
            end
        end
        return nil
    end

    local function tryBestUpgrade()
        if not S_FLAGS.smartUpgrade then return nil end
        local bestPerKind = {}
        local kindWeight = { unit_pc = 3.0, unit_console = 3.0, display = 2.0, seat = 1.6, keyboard = 1.2, mouse = 1.1 }
        for k, _ in pairs(kindWeight) do
            local list = getUnlockedByKind(k, level, snap)
            bestPerKind[k] = list[1]
        end

        local bestGoal = nil
        for _, rec in pairs(view.objects) do
            if rec.p and not view.busy[rec.p] then
                local cur = Catalog.BY_ID[rec.id]
                local w = cur and kindWeight[cur.kind]
                local topCand = cur and bestPerKind[cur.kind]
                if w and topCand and itemScore(topCand) > itemScore(cur) then
                    local desk = view.objects[rec.p]
                    local mode = desk and PlaceLogic.stationMode(desk, view)
                    local cand = topCand
                    if mode == "pc" and cand.tvOnly then
                        for _, alt in ipairs(getUnlockedByKind("display", level, snap)) do
                            if not alt.tvOnly then cand = alt break end
                        end
                    elseif mode == "console" and (cand.kind == "unit_pc" or cand.kind == "keyboard" or cand.kind == "mouse") then
                        cand = nil
                    end
                    if cand and itemScore(cand) > itemScore(cur) then
                        local tierGain = math.max(1, (cand.tier or 1) - (cur.tier or 1))
                        -- Bonus for upgrading lowest-tier bottleneck parts + affordable right now
                        local affordBonus = (spendable >= cand.price) and 1.35 or 1.0
                        local roi = ((tierGain * w * 1000000) / math.max(10000, cand.price)) * affordBonus
                        if not bestGoal or roi > bestGoal.roi then
                            bestGoal = { rec = rec, cur = cur, cand = cand, roi = roi }
                        end
                    end
                end
            end
        end

        if bestGoal then
            if spendable >= bestGoal.cand.price then
                return function()
                    return act("ROI Upgrade: " .. bestGoal.cur.name .. " -> " .. bestGoal.cand.name, function()
                        markBuyAttempt(bestGoal.cand.id)
                        sendAction("buy", { id = bestGoal.cand.id })
                    end)
                end
            else
                return function()
                    return saving("ROI Upgrade: " .. bestGoal.cand.name, bestGoal.cand.price)
                end
            end
        end
        return nil
    end

    local upgradeFirst = S_FLAGS.smartMode == "Max Stars (4-5★)"
        or (S_FLAGS.smartMode ~= "Fast Expand (Desks & Rooms)" and deskCount >= 5 and (level >= 5 or ((S_FLAGS.autoStars or S_FLAGS.kaitunMode) and (snap.rep or 0) < S_FLAGS.targetStars)))

    if upgradeFirst then
        local up = tryBestUpgrade()
        if up then return up() end
        local ex = tryExpandStation()
        if ex then return ex() end
    else
        local ex = tryExpandStation()
        if ex then return ex() end
        local up = tryBestUpgrade()
        if up then return up() end
    end

    -- 9. GOAL: Profit & Star Facilities (with duplicate-buy cooldown guard)
    if S_FLAGS.smartAppliances then
        for _, id in ipairs({ "snack_rack", "stove", "fridge", "coffee_machine", "vending", "arcade" }) do
            local item = Catalog.BY_ID[id]
            local recentF = recentBuyAt[id] and (os.clock() - recentBuyAt[id] < 6)
            if item and isOsShopBuyable(id, item, snap) and (placedCounts[id] or 0) == 0 and (snap.inventory[id] or 0) == 0 and not recentF and level >= (item.level or 1) then
                if findPoseForItem(id, view) then
                    if spendable >= item.price then
                        return act("Buy Facility: " .. item.name, function()
                            markBuyAttempt(id)
                            sendAction("buy", { id = id })
                        end)
                    else
                        return saving("Facility: " .. item.name, item.price)
                    end
                end
            end
        end
    end

    -- 10. Star Decor Boost when rating < Target Stars
    if (S_FLAGS.autoStars or S_FLAGS.kaitunMode or S_FLAGS.smartMode == "Max Stars (4-5★)") and (snap.rep or 0) < S_FLAGS.targetStars then
        local decoCount = 0
        for _, rec in pairs(view.objects) do
            local d = Catalog.BY_ID[rec.id]
            if d and d.kind == "decor" then decoCount += 1 end
        end
        if decoCount < 12 then
            local decos = getUnlockedByKind("decor", level, snap)
            local bestDeco = nil
            for _, d in ipairs(decos) do
                if (d.deco or 0) > 0 and d.cat ~= "home" and findPoseForItem(d.id, view) then
                    local ratio = (d.deco or 0) / d.price
                    if not bestDeco or ratio > bestDeco.ratio then
                        bestDeco = { item = d, ratio = ratio }
                    end
                end
            end
            if bestDeco then
                if spendable >= bestDeco.item.price then
                    return act("Star Decor: " .. bestDeco.item.name, function()
                        markBuyAttempt(bestDeco.item.id)
                        sendAction("buy", { id = bestDeco.item.id })
                    end)
                else
                    return saving("Star Decor: " .. bestDeco.item.name, bestDeco.item.price)
                end
            end
        end
    end

    -- 11. Remaining Game Licenses
    if S_FLAGS.smartLicenses then
        local ownedLic = {}
        for _, id in ipairs(snap.licenses or {}) do ownedLic[id] = true end
        local bestBest = (snap.appeal and snap.appeal.best) or {}
        local bestGame = nil
        for _, g in ipairs(Content.GAMES) do
            local tierOk = (g.minTier or 1) <= (bestBest[g.platform] or 1)
            if not ownedLic[g.id] and tierOk and level >= (g.level or 1) and spendable >= (g.price or 0) then
                if not bestGame or (g.pop or 0) > (bestGame.pop or 0) or ((g.pop == bestGame.pop) and g.price < bestGame.price) then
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

    -- 12. Hire Staff (ONLY when strictly profitable & not redundant)
    if S_FLAGS.smartStaff then
        local roleCounts = {}
        for _, st in ipairs(snap.staff or {}) do
            roleCounts[st.role] = (roleCounts[st.role] or 0) + 1
        end
        for _, role in ipairs(Content.STAFF_ROLES) do
            if isStaffUseful(role.id) and level >= (role.level or 1) and (roleCounts[role.id] or 0) == 0 then
                local newBills = bills + (role.salary or 0)
                local safeProfit = (not S_FLAGS.strictSalaryGuard) or (income >= newBills * 2.5 and money >= 500000 + reserve)
                if safeProfit and spendable >= (role.hireCost or 0) then
                    return act("Hire Staff: " .. role.name, function()
                        sendAction("hire", { role = role.id })
                    end)
                end
            end
        end
    end

    lastSmartSummary = "Optimal (Cash guarded)"
    return false
end

local function runSmartStep(force)
    if smartBusy then
        if os.clock() - smartBusySince > 12 then
            smartBusy = false
        else
            return false
        end
    end
    if not force and (os.clock() - lastSmartAction < 0.9) then return false end
    local snap = getSnap()
    if not snap then return false end
    local view = buildPlaceView()
    if not view then return false end

    smartBusy = true
    smartBusySince = os.clock()
    local ok, res = pcall(runSmartStepInner, snap, view)
    smartBusy = false
    if not ok then
        lastSmartSummary = "Engine recovered"
        logSmart("[RECOVER] " .. tostring(res))
        return false
    end
    return res == true
end

tabSmart:CreateButton({
    name = "Run 1 Smart Step Now",
    callback = function()
        task.spawn(function()
            if not runSmartStep(true) then
                logSmart("No safe/profitable upgrade right now (Cash protected).")
            end
        end)
    end,
})

tabSmart:CreateSection({ name = "Inventory & Bag Manager" })
local bagBtnRow = tabSmart:CreateGroup({ direction = "Horizontal" })
bagBtnRow:CreateButton({
    name = "Sell Common Bag Items",
    callback = function()
        local snap = getSnap()
        if not snap or not snap.inventory then return end
        local sold = 0
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                if item and item.price and item.price > 0 and item.place ~= "stock" and not item.rarity and not item.secret and not item.showcase and not (Catalog.isMahakarya and Catalog.isMahakarya(itemId)) then
                    sendAction("sellBag", { id = itemId, qty = qty })
                    sold += qty
                end
            end
        end
        notify("Bag Manager", sold > 0 and ("Sold " .. sold .. " common items.") or "No common bag items to sell.")
    end,
})
bagBtnRow:CreateButton({
    name = "Clear Index Badges",
    callback = function()
        sendAction("indexSeen", {})
        notify("Index", "Marked index entries seen.")
    end,
})

-- =========================================================
-- TAB 3: WARNETOS (SEMUA FITUR WARNETOS)
-- =========================================================
local tabOS = window:CreateTab({ name = "WarnetOS" })

-- 1. NetKita (Paket Internet)
tabOS:CreateSection({ name = "NetKita (Paket Internet)" })
local osNetText = tabOS:CreateText({ name = "Status NetKita", text = "Memuat paket internet..." })

local netPlanOpts = {}
local netLabelToId = {}
for _, pl in ipairs(Content.INTERNET_PLANS or {}) do
    local lbl = string.format("%s | %d Mbps | Cap %d PC | Pasang %s | Lv%d", pl.name or pl.id, pl.mbps or 0, pl.cap or 4, fmtMoney(pl.install or 0), pl.level or 1)
    table.insert(netPlanOpts, lbl)
    netLabelToId[lbl] = pl.id
end
local selectedNetId = netLabelToId[netPlanOpts[1]]
if #netPlanOpts > 0 then
    tabOS:CreateDropdown({
        name = "Pilih Paket NetKita",
        options = netPlanOpts,
        value = netPlanOpts[1],
        forgetState = true,
        callback = function(sel) selectedNetId = netLabelToId[sel] end,
    })
end
local osNetRow = tabOS:CreateGroup({ direction = "Horizontal" })
osNetRow:CreateButton({
    name = "Pasang Paket Terpilih",
    callback = function()
        if selectedNetId then
            sendAction("plan", { id = selectedNetId })
            notify("NetKita", "Mengajukan pemasangan paket " .. tostring(selectedNetId))
        end
    end,
})
osNetRow:CreateButton({
    name = "Upgrade Paket Berikutnya",
    callback = function()
        local snap = getSnap()
        if not snap then return end
        local cur = Content.PLAN_BY_ID[snap.internet]
        local curCap = cur and cur.cap or 0
        for _, pl in ipairs(Content.INTERNET_PLANS or {}) do
            if (pl.cap or 0) > curCap and (snap.level or 1) >= (pl.level or 1) then
                sendAction("plan", { id = pl.id })
                notify("NetKita", "Upgrade ke " .. (pl.name or pl.id))
                return
            end
        end
        notify("NetKita", "Sudah di paket tertinggi untuk level saat ini.")
    end,
})

-- 2. Lisensi Game
tabOS:CreateSection({ name = "Lisensi Game" })
local osGameText = tabOS:CreateText({ name = "Status Lisensi", text = "Memuat daftar lisensi game..." })

local gameOpts = {}
local gameLabelToId = {}
do
    local sortedGames = {}
    for _, g in ipairs(Content.GAMES or {}) do table.insert(sortedGames, g) end
    table.sort(sortedGames, function(a, b) return (a.price or 0) < (b.price or 0) end)
    for _, g in ipairs(sortedGames) do
        local lbl = string.format("%s [%s | T%d | Lv%d | %s]", g.name or g.id, tostring(g.platform or "pc"), g.minTier or 1, g.level or 1, fmtMoney(g.price or 0))
        table.insert(gameOpts, lbl)
        gameLabelToId[lbl] = g.id
    end
end
local selectedGameId = gameLabelToId[gameOpts[1]]
if #gameOpts > 0 then
    tabOS:CreateDropdown({
        name = "Pilih Lisensi Game",
        options = gameOpts,
        value = gameOpts[1],
        forgetState = true,
        callback = function(sel) selectedGameId = gameLabelToId[sel] end,
    })
end
local osGameRow = tabOS:CreateGroup({ direction = "Horizontal" })
osGameRow:CreateButton({
    name = "Beli Lisensi Terpilih",
    callback = function()
        if selectedGameId then
            sendAction("license", { id = selectedGameId })
            notify("Lisensi Game", "Membeli lisensi " .. tostring(selectedGameId))
        end
    end,
})
osGameRow:CreateButton({
    name = "Beli Semua Terjangkau",
    callback = function()
        local snap = getSnap()
        if not snap then return end
        local owned = {}
        for _, id in ipairs(snap.licenses or {}) do owned[id] = true end
        local cash = snap.money or 0
        local bought = 0
        for _, g in ipairs(Content.GAMES or {}) do
            if not owned[g.id] and (snap.level or 1) >= (g.level or 1) and cash >= (g.price or 0) then
                sendAction("license", { id = g.id })
                cash -= (g.price or 0)
                bought += 1
            end
        end
        notify("Lisensi Game", bought > 0 and ("Membeli " .. bought .. " lisensi game.") or "Tidak ada lisensi baru yang terjangkau.")
    end,
})

-- 3. Karyawan (Staff)
tabOS:CreateSection({ name = "Karyawan (Staff)" })
local osStaffText = tabOS:CreateText({ name = "Status Karyawan", text = "Memuat data karyawan..." })

local staffOpts = {}
local staffLabelToId = {}
for _, role in ipairs(Content.STAFF_ROLES or {}) do
    local lbl = string.format("%s | Rekrut %s | Gaji %s/hari | Lv%d", role.name or role.id, fmtMoney(role.hireCost or 0), fmtMoney(role.salary or 0), role.level or 1)
    table.insert(staffOpts, lbl)
    staffLabelToId[lbl] = role.id
end
local selectedStaffRole = staffLabelToId[staffOpts[1]]
if #staffOpts > 0 then
    tabOS:CreateDropdown({
        name = "Pilih Peran Karyawan",
        options = staffOpts,
        value = staffOpts[1],
        forgetState = true,
        callback = function(sel) selectedStaffRole = staffLabelToId[sel] end,
    })
end
local osStaffRow = tabOS:CreateGroup({ direction = "Horizontal" })
osStaffRow:CreateButton({
    name = "Rekrut Karyawan",
    callback = function()
        if selectedStaffRole then
            sendAction("hire", { role = selectedStaffRole })
            notify("Karyawan", "Merekrut " .. tostring(selectedStaffRole))
        end
    end,
})
osStaffRow:CreateButton({
    name = "Pecat Semua",
    callback = function()
        local snap = getSnap()
        if not snap or not snap.staff or #snap.staff == 0 then
            notify("Karyawan", "Tidak ada karyawan aktif.")
            return
        end
        for _, st in ipairs(snap.staff) do
            sendAction("fire", { uid = st.uid })
        end
        notify("Karyawan", "Memecat " .. #snap.staff .. " karyawan.")
    end,
})

-- 4. Ekspansi Ruangan (Zones)
tabOS:CreateSection({ name = "Ekspansi Ruangan" })
local osRoomText = tabOS:CreateText({ name = "Ruangan Dimiliki", text = "Memuat ruangan..." })

local roomOpts = {}
local roomLabelToId = {}
for _, z in ipairs(Content.ZONES or {}) do
    if (z.price or 0) > 0 then
        local lbl = string.format("%s [%s | Lt%d | Lv%d | %s]", z.buyName or z.name or z.id, z.id, z.floor or 1, z.level or 1, fmtMoney(z.price or 0))
        table.insert(roomOpts, lbl)
        roomLabelToId[lbl] = z.id
    end
end
local selectedRoomId = roomLabelToId[roomOpts[1]]
if #roomOpts > 0 then
    tabOS:CreateDropdown({
        name = "Pilih Ruangan",
        options = roomOpts,
        value = roomOpts[1],
        forgetState = true,
        callback = function(sel) selectedRoomId = roomLabelToId[sel] end,
    })
    tabOS:CreateButton({
        name = "Beli Ruangan Terpilih",
        callback = function()
            if selectedRoomId then
                sendAction("buyRoom", { zone = selectedRoomId })
                notify("Ruangan", "Membeli ruangan " .. tostring(selectedRoomId))
            end
        end,
    })
end

-- 5. Menu Kafe & Stok
tabOS:CreateSection({ name = "Menu Kafe & Stok" })
local osMenuText = tabOS:CreateText({ name = "Stok Kafe", text = "Memuat stok kafe..." })
local osMenuRow = tabOS:CreateGroup({ direction = "Horizontal" })
osMenuRow:CreateButton({
    name = "Restock Menu Rendah",
    callback = function()
        local snap = getSnap()
        if not snap then return end
        local bought = 0
        for _, m in ipairs(snap.menu or {}) do
            if m.hasAppliance and (m.stock or 0) < S_FLAGS.restockThreshold then
                for _, item in ipairs(Catalog.ITEMS) do
                    if item.food == m.id and (snap.level or 1) >= (item.level or 1) then
                        sendAction("buy", { id = item.id })
                        bought += 1
                        break
                    end
                end
            end
        end
        notify("Menu Kafe", bought > 0 and ("Membeli stok untuk " .. bought .. " menu.") or "Semua stok aman.")
    end,
})
osMenuRow:CreateButton({
    name = "Reset Semua Harga ke Fair",
    callback = function()
        sendAction("priceFairAll", {})
        notify("Billing", "Semua tarif PC & Konsol direset ke Harga Fair (100%).")
    end,
})

-- 6. Renovasi & Branding
tabOS:CreateSection({ name = "Renovasi & Branding" })
tabOS:CreateInput({
    name = "Ganti Nama Warnet",
    placeholder = "Ketik nama warnet baru...",
    forgetState = true,
    callback = function(txt)
        if type(txt) == "string" and #txt >= 2 then
            sendAction("rename", { name = txt })
            notify("Branding", "Nama warnet diubah ke: " .. txt)
        end
    end,
})

local floorOpts = {}
local floorNameToId = {}
for _, fl in ipairs(Content.FLOORS or {}) do
    local lbl = fl.name .. " (" .. fmtMoney(fl.price) .. ")"
    table.insert(floorOpts, lbl)
    floorNameToId[lbl] = fl.id
end
local selectedFloorId = floorNameToId[floorOpts[1]]
if #floorOpts > 0 then
    tabOS:CreateDropdown({
        name = "Gaya Lantai",
        options = floorOpts,
        value = floorOpts[1],
        forgetState = true,
        callback = function(sel) selectedFloorId = floorNameToId[sel] end,
    })
    tabOS:CreateButton({
        name = "Terapkan Lantai ke Semua Ruangan",
        callback = function()
            local snap = getSnap()
            if not snap or not selectedFloorId then return end
            for _, zId in ipairs(snap.zones or { "A" }) do
                sendAction("paint", { what = "floor", zone = zId, value = selectedFloorId })
            end
            notify("Renovasi", "Lantai diterapkan ke semua ruangan.")
        end,
    })
end

local wallOpts = {}
local wallNameToId = {}
for _, wl in ipairs(Content.WALLS or {}) do
    local lbl = (wl.name or wl.id) .. " (" .. fmtMoney(wl.price or 0) .. ")"
    table.insert(wallOpts, lbl)
    wallNameToId[lbl] = wl.id
end
local selectedWallId = wallNameToId[wallOpts[1]]
if #wallOpts > 0 then
    tabOS:CreateDropdown({
        name = "Cat Dinding",
        options = wallOpts,
        value = wallOpts[1],
        forgetState = true,
        callback = function(sel) selectedWallId = wallNameToId[sel] end,
    })
    tabOS:CreateButton({
        name = "Terapkan Dinding ke Semua Ruangan",
        callback = function()
            local snap = getSnap()
            if not snap or not selectedWallId then return end
            for _, zId in ipairs(snap.zones or { "A" }) do
                sendAction("paint", { what = "wall", zone = zId, value = selectedWallId })
            end
            notify("Renovasi", "Cat dinding diterapkan ke semua ruangan.")
        end,
    })
end

tabOS:CreateToggle({
    name = "Auto Buka Lantai Rumah (Lv 35+)",
    flag = "AutoHomeOpen",
    value = false,
    callback = function(v) S_FLAGS.autoHomeOpen = v end,
})

-- 7. Keuangan, Free Cash & Index
tabOS:CreateSection({ name = "Keuangan, Free Cash & Index" })
local osFinanceText = tabOS:CreateText({ name = "Laporan Keuangan Hari Ini", text = "Memuat laporan keuangan..." })
local osUtilRow1 = tabOS:CreateGroup({ direction = "Horizontal" })
osUtilRow1:CreateButton({
    name = "Klaim Hadiah Grup",
    callback = function()
        sendAction("groupClaim", { status = "Joined" })
        notify("Free Cash", "Mengajukan klaim hadiah grup.")
    end,
})
osUtilRow1:CreateButton({
    name = "Klaim Offline",
    callback = function()
        sendAction("offlineClaim", {})
        notify("Free Cash", "Mengajukan klaim pendapatan offline.")
    end,
})
local osUtilRow2 = tabOS:CreateGroup({ direction = "Horizontal" })
osUtilRow2:CreateButton({
    name = "Bersihkan Badge Index",
    callback = function()
        sendAction("indexSeen", {})
        notify("Index", "Semua badge index ditandai sudah dilihat.")
    end,
})
osUtilRow2:CreateButton({
    name = "Simpan Server",
    callback = function()
        sendAction("saveNow", {})
        notify("WarnetOS", "Data warnet disimpan ke server.")
    end,
})

-- =========================================================
-- TAB 4: AUTO FARM, MISSIONS & STARS
-- =========================================================
local tabFarm = window:CreateTab({ name = "Auto Farm" })

tabFarm:CreateSection({ name = "Customer Priority & Filter (Jam Main)" })
tabFarm:CreateToggle({
    name = "Auto Serve & Assign Queue",
    description = "Seats queued customers automatically.",
    flag = "AutoServeQueue",
    value = false,
    callback = function(v) S_FLAGS.autoServeQueue = v end,
})
tabFarm:CreateToggle({
    name = "Priority Longest Hours First",
    description = "Sorts queue so customers ordering the most hours get seated first.",
    flag = "PriorityHours",
    value = true,
    callback = function(v) S_FLAGS.priorityHours = v end,
})
tabFarm:CreateSlider({
    name = "Min Customer Hours",
    description = "Minimum hours required when Auto Reject Below Min Hours is ON.",
    range = { 1, 8 },
    increment = 1,
    value = 2,
    suffix = " jam",
    flag = "MinCustomerHours",
    callback = function(v) S_FLAGS.minCustomerHours = v end,
})
tabFarm:CreateToggle({
    name = "Auto Reject Below Min Hours",
    description = "Rejects customers requesting fewer hours than Min Customer Hours.",
    flag = "RejectLowHours",
    value = false,
    callback = function(v) S_FLAGS.rejectLowHours = v end,
})
tabFarm:CreateToggle({
    name = "VIP Seat Routing (Longest -> Best Star Desk)",
    description = "Assigns longest-hour customers directly to your highest-star free stations.",
    flag = "VipSeatRouting",
    value = true,
    callback = function(v) S_FLAGS.vipSeatRouting = v end,
})

tabFarm:CreateSection({ name = "Dynamic Pricing" })
tabFarm:CreateToggle({ name = "Auto Apply Pricing Strategy", flag = "AutoFairPrice", value = false, callback = function(v) S_FLAGS.autoFairPrice = v end })
tabFarm:CreateDropdown({
    name = "Pricing Strategy",
    options = { "Fair (100%)", "Profit (+10%)", "Max Profit (+20%)", "Rep Boost (-10%)" },
    value = "Fair (100%)",
    flag = "PricingMode",
    callback = function(v) S_FLAGS.pricingMode = v end,
})

tabFarm:CreateSection({ name = "Warnet Operations" })
tabFarm:CreateToggle({ name = "Auto Open Warnet", flag = "AutoOpen", value = false, callback = function(v) S_FLAGS.autoOpen = v end })
tabFarm:CreateToggle({ name = "Auto Clean Trash", flag = "AutoClean", value = false, callback = function(v) S_FLAGS.autoClean = v end })
tabFarm:CreateToggle({ name = "Auto Repair Broken Stations", flag = "AutoRepair", value = false, callback = function(v) S_FLAGS.autoRepair = v end })
tabFarm:CreateToggle({ name = "Auto Cook & Deliver Orders", flag = "AutoCookDeliver", value = false, callback = function(v) S_FLAGS.autoCookDeliver = v end })
tabFarm:CreateToggle({ name = "Auto Restock Cafe Stock", flag = "AutoRestock", value = false, callback = function(v) S_FLAGS.autoRestock = v end })
tabFarm:CreateSlider({ name = "Restock Threshold", range = { 1, 30 }, increment = 1, value = 6, flag = "RestockThreshold", callback = function(v) S_FLAGS.restockThreshold = v end })
tabFarm:CreateToggle({ name = "Instant ProximityPrompts", flag = "InstantPrompt", value = false, callback = function(v) S_FLAGS.instantPrompt = v end })

tabFarm:CreateSection({ name = "Auto Quests, Missions & Stars" })
tabFarm:CreateToggle({
    name = "Auto Reach Target Stars (Auto Capai Bintang)",
    description = "Prioritizes AC, decor, station stars, and zero-penalty service until rating reaches target.",
    flag = "AutoStars",
    value = false,
    callback = function(v) S_FLAGS.autoStars = v end,
})
tabFarm:CreateSlider({
    name = "Target Stars",
    range = { 3.0, 5.0 },
    increment = 0.1,
    value = 4.2,
    suffix = "★",
    flag = "TargetStars",
    callback = function(v) S_FLAGS.targetStars = v end,
})
tabFarm:CreateToggle({
    name = "Auto Main Missions (m1-m14)",
    description = "Automatically handles mission objectives (including store visits m13/m14, console m9, sultan PC m12).",
    flag = "AutoMissions",
    value = false,
    callback = function(v) S_FLAGS.autoMissions = v end,
})
tabFarm:CreateToggle({
    name = "Auto Town Citizen Quests",
    description = "Accepts NPC quests, catches stray cats, buys warung fetch orders, delivers to houses, and hands in.",
    flag = "AutoQuests",
    value = false,
    callback = function(v) S_FLAGS.autoQuests = v if not v then stopWalking() end end,
})
tabFarm:CreateToggle({ name = "Auto Collect Rare Cards", flag = "AutoCards", value = false, callback = function(v) S_FLAGS.autoCards = v if not v then stopWalking() end end })
tabFarm:CreateToggle({ name = "Auto Collect Town Gifts", flag = "AutoGifts", value = false, callback = function(v) S_FLAGS.autoGifts = v if not v then stopWalking() end end })

-- =========================================================
-- TAB 5: TOKO, KOTA & BYTE
-- =========================================================
local tabTown = window:CreateTab({ name = "Toko & Kota" })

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
        local label = string.format("%s [%s | Lv%d | %s]", item.name, item.kind or item.cat or "?", item.level or 1, fmtMoney(item.price))
        table.insert(catalogOptions, label)
        optionToId[label] = item.id
    end
end

local selectedBuyItemId = optionToId[catalogOptions[1]]
tabTown:CreateDropdown({
    name = "Catalog Item",
    options = catalogOptions,
    value = catalogOptions[1],
    forgetState = true,
    callback = function(sel) selectedBuyItemId = optionToId[sel] end,
})

local buyRow = tabTown:CreateGroup({ direction = "Horizontal" })
buyRow:CreateButton({
    name = "Buy Item",
    callback = function()
        if selectedBuyItemId then
            markBuyAttempt(selectedBuyItemId)
            sendAction("buy", { id = selectedBuyItemId })
        end
    end,
})
buyRow:CreateButton({
    name = "Buy & Auto-Place",
    callback = function()
        if not selectedBuyItemId then return end
        markBuyAttempt(selectedBuyItemId)
        sendAction("buy", { id = selectedBuyItemId })
        task.delay(0.45, function()
            local view = buildPlaceView()
            local pose = view and findPoseForItem(selectedBuyItemId, view)
            if pose then
                markPlaceAttempt(selectedBuyItemId, pose)
                sendAction("place", { item = selectedBuyItemId, pose = pose })
            else
                notify("Auto-Place", "Bought to bag; no valid free pose.")
            end
        end)
    end,
})

tabTown:CreateSection({ name = "Town Stores & Navigation" })

tabTown:CreateToggle({
    name = "Auto Buy Town Store Rare Items (-10%)",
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
                return s:GetPivot().Position, p
            end
        end
    end
    return nil, nil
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
    name = "Destination",
    options = navTargets,
    value = navTargets[1],
    forgetState = true,
    callback = function(sel) selectedNav = sel end,
})

local navBtnRow = tabTown:CreateGroup({ direction = "Horizontal" })
navBtnRow:CreateButton({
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
                notify("Navigating", "Gliding safely to " .. selectedNav .. " (press WASD or Stop to cancel)")
                local arrived = safeWalkTo(pos, 5, 45)
                if arrived then
                    notify("Arrived", "Reached " .. selectedNav)
                else
                    notify("Cancelled", "Stopped walking.")
                end
            else
                notify("Navigation", "Destination not found.")
            end
        end)
    end,
})
navBtnRow:CreateButton({
    name = "Stop Walking",
    callback = function()
        stopWalking()
        notify("Navigation", "Walking stopped.")
    end,
})

tabTown:CreateSection({ name = "Auto Warung Buffs" })

local WARUNG_BUFF_MAP = {
    ["XP +30% (Nasi Rendang)"] = { warung = "padang", item = "nasi_rendang", buff = "smart", price = 25000 },
    ["Speed +35% (Kopi Susu)"] = { warung = "kopi", item = "kopi_susu", buff = "fast", price = 8000 },
    ["Repair +60% (Bakso Urat)"] = { warung = "bakso", item = "bakso", buff = "handy", price = 15000 },
    ["Cook +60% (Es Jeruk)"] = { warung = "esteh", item = "es_jeruk", buff = "chef", price = 7000 },
}

tabTown:CreateToggle({
    name = "Auto Eat Warung Buff",
    description = "Walks to the selected warung and eats when the buff expires.",
    flag = "AutoWarungBuffs",
    value = false,
    callback = function(v)
        S_FLAGS.autoWarungBuffs = v
        if not v then stopWalking() end
    end,
})
tabTown:CreateDropdown({
    name = "Preferred Warung Buff",
    options = { "XP +30% (Nasi Rendang)", "Speed +35% (Kopi Susu)", "Repair +60% (Bakso Urat)", "Cook +60% (Es Jeruk)" },
    value = "XP +30% (Nasi Rendang)",
    flag = "WarungBuffChoice",
    callback = function(v) S_FLAGS.warungBuffChoice = v end,
})
tabTown:CreateButton({
    name = "Eat Selected Buff Now",
    callback = function()
        task.spawn(function()
            local cfg = WARUNG_BUFF_MAP[S_FLAGS.warungBuffChoice]
            if not cfg then return end
            local wPos = getWarungPos(cfg.warung)
            if wPos and safeWalkTo(wPos, 7, 30) then
                sendAction("eat", { warung = cfg.warung, item = cfg.item })
                notify("Warung Buff", "Ate " .. cfg.item .. "!")
            end
        end)
    end,
})

tabTown:CreateSection({ name = "Professor Byte (Mahakarya)" })

local byteStatusText = tabTown:CreateText({ name = "Byte Status", text = "Checking..." })
local byteRow = tabTown:CreateGroup({ direction = "Horizontal" })
byteRow:CreateButton({ name = "Claim Craft", callback = function() sendAction("byteClaim", {}) end })
byteRow:CreateButton({ name = "Resume Summon", callback = function() sendAction("byteSummonResume", {}) end })
tabTown:CreateToggle({
    name = "Auto Craft Affordable Byte Offers",
    flag = "AutoByteCraft",
    value = false,
    callback = function(v) S_FLAGS.autoByteCraft = v end,
})

-- =========================================================
-- TAB 6: PERFORMA, ESP & MISC
-- =========================================================
local tabPerf = window:CreateTab({ name = "Performa & ESP" })

tabPerf:CreateSection({ name = "Performance Optimization (Potato / AFK)" })

local savedMaterials = {}
local savedEffects = {}

local function applyNoTexture(enabled)
    pcall(function()
        if enabled then
            Lighting.GlobalShadows = false
            for _, d in ipairs(workspace:GetDescendants()) do
                if d:IsA("BasePart") then
                    if not savedMaterials[d] then
                        savedMaterials[d] = { mat = d.Material, shadow = d.CastShadow }
                    end
                    d.Material = Enum.Material.SmoothPlastic
                    d.CastShadow = false
                elseif d:IsA("Texture") or d:IsA("Decal") then
                    if savedEffects[d] == nil then savedEffects[d] = d.Transparency end
                    d.Transparency = 1
                elseif d:IsA("ParticleEmitter") or d:IsA("Trail") or d:IsA("Beam") or d:IsA("Smoke") or d:IsA("Fire") then
                    if savedEffects[d] == nil then savedEffects[d] = d.Enabled end
                    d.Enabled = false
                end
            end
        else
            Lighting.GlobalShadows = true
            for d, info in pairs(savedMaterials) do
                if d and d.Parent then
                    pcall(function()
                        d.Material = info.mat
                        d.CastShadow = info.shadow
                    end)
                end
            end
            for d, val in pairs(savedEffects) do
                if d and d.Parent then
                    pcall(function()
                        if d:IsA("Texture") or d:IsA("Decal") then
                            d.Transparency = val
                        else
                            d.Enabled = val
                        end
                    end)
                end
            end
            table.clear(savedMaterials)
            table.clear(savedEffects)
        end
    end)
end

onCleanup(function()
    if S_FLAGS.noTexture then
        applyNoTexture(false)
    end
end)

tabPerf:CreateToggle({
    name = "No Texture / Potato Mode",
    description = "Replaces textures/materials with SmoothPlastic, hides decals, disables shadows & particles.",
    flag = "NoTexture",
    value = false,
    callback = function(v)
        S_FLAGS.noTexture = v
        applyNoTexture(v)
    end,
})

tabPerf:CreateToggle({
    name = "Disable 3D Rendering (Ultra AFK)",
    description = "Pauses 3D world rendering to slash CPU/GPU usage during Kaitun AFK. UI stays visible.",
    flag = "Disable3DRender",
    value = false,
    callback = function(v)
        S_FLAGS.disable3DRender = v
        pcall(function() RunService:Set3dRenderingEnabled(not v) end)
    end,
})

tabPerf:CreateToggle({
    name = "Hide Other Players & Town Traffic",
    description = "Hides traffic & other players locally to reduce draw calls.",
    flag = "HideCrowds",
    value = false,
    callback = function(v) S_FLAGS.hideCrowds = v end,
})

tabPerf:CreateSlider({
    name = "FPS Cap",
    description = "Lower to 15-30 for cool AFK runs, or 120-240 for smooth play.",
    range = { 15, 240 },
    increment = 5,
    value = 60,
    suffix = " FPS",
    flag = "FpsCap",
    callback = function(v)
        S_FLAGS.fpsCap = v
        if setfpscap then pcall(setfpscap, v) end
    end,
})

tabPerf:CreateSection({ name = "Visuals (ESP)" })
tabPerf:CreateToggle({ name = "Rare Card & Gift ESP", flag = "EspLife", value = false, callback = function(v) S_FLAGS.espLife = v end })
tabPerf:CreateToggle({ name = "Warnet Tasks ESP (Trash / Repair)", flag = "EspTasks", value = false, callback = function(v) S_FLAGS.espTasks = v end })

tabPerf:CreateSection({ name = "Player & Hub" })
tabPerf:CreateSlider({
    name = "WalkSpeed",
    description = "Default 12.6. Safe MOVE_GUARD limit is ~16.3.",
    range = { 10, 40 },
    increment = 0.5,
    value = 12.6,
    flag = "WalkSpeed",
    callback = function(v) S_FLAGS.walkSpeed = v end,
})
tabPerf:CreateToggle({ name = "Anti-AFK", flag = "AntiAfk", value = true, callback = function(v) S_FLAGS.antiAfk = v end })
tabPerf:CreateToggle({ name = "Auto Dismiss Day Report", flag = "AutoDayContinue", value = true, callback = function(v) S_FLAGS.autoDayContinue = v end })
tabPerf:CreateToggle({ name = "Auto Claim Offline Earnings", flag = "AutoOfflineClaim", value = true, callback = function(v) S_FLAGS.autoOfflineClaim = v end })

local hubBtnRow = tabPerf:CreateGroup({ direction = "Horizontal" })
hubBtnRow:CreateButton({ name = "Center UI", callback = function() clampWindow(true) end })
hubBtnRow:CreateButton({ name = "Skip Tutorial", callback = function() sendAction("tutSkip", {}) end })
hubBtnRow:CreateButton({ name = "Unload Hub", callback = function() fullCleanup() end })

-- =========================================================
-- TAB 6: LOGS & AUTO-RESOLVE COMPLAINTS
-- =========================================================
local tabLogs = window:CreateTab({ name = "Logs" })

tabLogs:CreateToggle({
    name = "Auto-Resolve Customer Complaints",
    description = "Detects customer complaints (price, lag, hot, trash, broken, order, queue) and fixes them automatically.",
    flag = "AutoResolveComplaints",
    value = true,
    callback = function(v) S_FLAGS.autoResolveComplaints = v end,
})

local complaintHistory = {}
local complaintConsole = tabLogs:CreateConsole({
    name = "Customer Complaints & Auto-Fixes",
    height = 110,
    follow = true,
    maxLines = 80,
})

local activityConsole = tabLogs:CreateConsole({
    name = "Activity & Progression Log",
    height = 110,
    follow = true,
    maxLines = 80,
})

local sysConsole = tabLogs:CreateConsole({
    name = "Console & Game Toasts Log",
    height = 110,
    follow = true,
    maxLines = 80,
})

local function logComplaint(msg)
    local line = os.date("%H:%M:%S ") .. msg
    table.insert(complaintHistory, line)
    if #complaintHistory > 120 then table.remove(complaintHistory, 1) end
    pcall(function() complaintConsole:Append(line) end)
end

logActivityFn = function(msg)
    pcall(function() activityConsole:Append(os.date("%H:%M:%S ") .. msg) end)
end

local function logSystem(msg)
    pcall(function() sysConsole:Append(os.date("%H:%M:%S ") .. msg) end)
end

local logBtnRow = tabLogs:CreateGroup({ direction = "Horizontal" })
logBtnRow:CreateButton({
    name = "Clear All Logs",
    callback = function()
        table.clear(complaintHistory)
        pcall(function() complaintConsole:Set("") end)
        pcall(function() activityConsole:Set("") end)
        pcall(function() sysConsole:Set("") end)
    end,
})
logBtnRow:CreateButton({
    name = "Copy Complaints",
    callback = function()
        if setclipboard then
            setclipboard(table.concat(complaintHistory, "\n"))
            notify("Logs", "Copied complaint log to clipboard.")
        end
    end,
})

-- Auto-resolve handler triggered by customer complaint toasts
local function handleComplaintToast(txt)
    local low = string.lower(txt or "")
    local isComplaint = string.find(low, "kecewa", 1, true)
        or string.find(low, "mahal", 1, true)
        or string.find(low, "bosan menunggu", 1, true)
        or string.find(low, "rusak", 1, true)
        or string.find(low, "sampah", 1, true)
        or string.find(low, "panas", 1, true)
        or string.find(low, "lemot", 1, true)
        or string.find(low, "tidak diantar", 1, true)
    if not isComplaint then return end

    logComplaint("[KELUHAN] " .. txt)
    if not (S_FLAGS.autoResolveComplaints or S_FLAGS.kaitunMode) then return end

    task.spawn(function()
        local snap = getSnap()
        if not snap then return end

        -- 1. Price too high
        if string.find(low, "kemahalan", 1, true) or string.find(low, "mahal", 1, true) then
            sendAction("priceFairAll", {})
            logComplaint("  -> [FIX] Reset all prices to Fair (priceFairAll).")
        end

        -- 2. Internet lag
        if string.find(low, "lemot", 1, true) then
            local curPlan = Content.PLAN_BY_ID[snap.internet]
            local curCap = curPlan and curPlan.cap or 4
            local upgraded = false
            for _, plan in ipairs(Content.INTERNET_PLANS) do
                if plan.cap > curCap and (snap.level or 1) >= (plan.level or 1) and (snap.money or 0) >= (plan.install or 0) then
                    sendAction("plan", { id = plan.id })
                    logComplaint("  -> [FIX] Upgraded internet to " .. plan.name .. ".")
                    upgraded = true
                    break
                end
            end
            if not upgraded then
                logComplaint("  -> [INFO] Need more cash/level to upgrade internet.")
            end
        end

        -- 3. Hot room (No AC) — guard against duplicate AC purchases
        if string.find(low, "panas", 1, true) then
            local hasAc = (snap.inventory and (snap.inventory.ac_unit or 0) > 0)
            local lotM = getLotModel()
            if not hasAc and lotM and lotM:FindFirstChild("Objects") then
                for _, o in ipairs(lotM.Objects:GetChildren()) do
                    if o.Name == "ac_unit" then hasAc = true break end
                end
            end
            local recentAc = recentBuyAt.ac_unit and (os.clock() - recentBuyAt.ac_unit < 10)
            local ac = Catalog.BY_ID.ac_unit
            if hasAc or recentAc then
                logComplaint("  -> [INFO] AC already owned/pending placement.")
            elseif ac and (snap.level or 1) >= (ac.level or 3) and ((snap.money or 0) - effectiveReserve(snap)) >= ac.price then
                markBuyAttempt("ac_unit")
                sendAction("buy", { id = "ac_unit" })
                logComplaint("  -> [FIX] Bought AC 1 PK (auto-placing from bag).")
            else
                logComplaint("  -> [INFO] Saving for AC 1 PK (" .. fmtMoney(math.max(0, (snap.money or 0) - effectiveReserve(snap))) .. " / " .. fmtMoney(ac and ac.price or 1200000) .. " spendable).")
            end
        end

        -- 4. Trash near desk (avoid movingLock contention with doLotMaintenance)
        if string.find(low, "sampah", 1, true) then
            if movingLock then
                logComplaint("  -> [FIX] Queued trash cleanup (worker busy).")
            else
                local lot = getLotModel()
                local objs = lot and lot:FindFirstChild("Objects")
                local cleaned = 0
                if objs then
                    for _, o in ipairs(objs:GetChildren()) do
                        if string.sub(o.Name, 1, 6) == "trash_" then
                            local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                            if p and p.Enabled then
                                triggerPrompt(p, true)
                                cleaned += 1
                            end
                        end
                    end
                end
                logComplaint("  -> [FIX] Cleaned " .. cleaned .. " trash item(s).")
            end
        end

        -- 5. Broken PC / Console (avoid movingLock contention with doLotMaintenance)
        if string.find(low, "rusak", 1, true) then
            if movingLock then
                logComplaint("  -> [FIX] Queued repair (worker busy).")
            else
                local lot = getLotModel()
                local objs = lot and lot:FindFirstChild("Objects")
                local repaired = 0
                if objs then
                    for _, o in ipairs(objs:GetChildren()) do
                        local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                        if p and p.Enabled and (string.find(p.ActionText or "", "Perbaiki", 1, true) or string.find(p.ObjectText or "", "Perbaiki", 1, true)) then
                            triggerPrompt(p, true)
                            repaired += 1
                        end
                    end
                end
                logComplaint("  -> [FIX] Triggered repair on " .. repaired .. " station(s).")
            end
        end

        -- 6. Queue wait too long
        if string.find(low, "antre", 1, true) or string.find(low, "bosan menunggu", 1, true) then
            local seated = 0
            for _, cust in ipairs(snap.queue or {}) do
                if cust and cust.id then
                    sendAction("assign", { desk = "auto", id = cust.id })
                    sendAction("serveQueued", { id = cust.id })
                    seated += 1
                end
            end
            logComplaint("  -> [FIX] Flushed queue (" .. seated .. " customer(s) assigned).")
        end

        -- 7. Undelivered food order
        if string.find(low, "tidak diantar", 1, true) or string.find(low, "pesanan", 1, true) then
            for _, m in ipairs(snap.menu or {}) do
                if m.hasAppliance and (m.stock or 0) <= 0 then
                    for _, item in ipairs(Catalog.ITEMS) do
                        if item.food == m.id and (snap.money or 0) >= item.price then
                            sendAction("buy", { id = item.id })
                            logComplaint("  -> [FIX] Restocked empty " .. item.name .. ".")
                            break
                        end
                    end
                end
            end
        end
    end)
end

trackConn(Remotes:WaitForChild("Toast").OnClientEvent, function(data)
    if type(data) == "table" and type(data.text) == "string" then
        local prefix = data.bad and "[TOAST:ERR] " or "[TOAST] "
        logSystem(prefix .. data.text)
        handleComplaintToast(data.text)
    end
end)

trackConn(LogService.MessageOut, function(msg, msgType)
    local tag = "[PRINT] "
    if msgType == Enum.MessageType.MessageWarning then tag = "[WARN] "
    elseif msgType == Enum.MessageType.MessageError then tag = "[ERROR] "
    elseif msgType == Enum.MessageType.MessageInfo then tag = "[INFO] "
    end
    logSystem(tag .. tostring(msg))
end)

-- =========================================================
-- TAB 7: INFO
-- =========================================================
local tabInfo = window:CreateTab({ name = "Info" })

tabInfo:CreateText({
    name = "Warnetopia Hub v4.0",
    text = "Dibuat oleh: Aripaja\nUI Framework: Rayfield Gen2 + Ops Mini-HUD\nRepository: github.com/luckyckz/warnetopia-hub",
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
-- BACKGROUND WORKERS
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

-- Auto Day Report
trackConn(Remotes:WaitForChild("DayReport").OnClientEvent, function()
    if S_FLAGS.autoDayContinue or S_FLAGS.kaitunMode then
        task.delay(0.4, function()
            local w = findWindowsRef()
            if w and w.modal and w.modal.Parent and w.closeModal then
                pcall(function() w:closeModal() end)
            end
            sendAction("dayContinue", {})
        end)
    end
end)

-- Event-Driven Instant Prompt + WalkSpeed + Crowd Hider
trackConn(workspace.DescendantAdded, function(d)
    if S_FLAGS.instantPrompt and d:IsA("ProximityPrompt") and d.HoldDuration ~= 0 then
        d.HoldDuration = 0
    end
    if S_FLAGS.noTexture then
        if d:IsA("BasePart") then
            d.Material = Enum.Material.SmoothPlastic
            d.CastShadow = false
        elseif d:IsA("Texture") or d:IsA("Decal") then
            d.Transparency = 1
        end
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
        if S_FLAGS.hideCrowds then
            local ct = workspace:FindFirstChild("ClientTraffic")
            if ct then
                for _, m in ipairs(ct:GetDescendants()) do
                    if m:IsA("BasePart") then m.LocalTransparencyModifier = 1 end
                end
            end
            for _, pl in ipairs(Players:GetPlayers()) do
                if pl ~= LocalPlayer and pl.Character then
                    for _, m in ipairs(pl.Character:GetDescendants()) do
                        if m:IsA("BasePart") then m.LocalTransparencyModifier = 1 end
                    end
                end
            end
        end
        task.wait(0.5)
    end
end)

-- ESP Manager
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
            if not keep[child.Name] then child:Destroy() end
        end
        task.wait(0.75)
    end
end)

-- Main Dashboard & Non-Blocking Automation Loop
local lastFairCheck = 0
local lastRestockCheck = 0
local lastTownRareCheck = 0
local lastBuffCheck = 0
local missionVisitedStores = {}
local sessionStartTime = os.clock()
local sessionStartMoney = nil
local hubServedCount = 0
local hubRejectedCount = 0
local recentHandledCust = {}

local function getPricingMultiplier()
    if S_FLAGS.pricingMode == "Profit (+10%)" then return 1.1
    elseif S_FLAGS.pricingMode == "Max Profit (+20%)" then return 1.2
    elseif S_FLAGS.pricingMode == "Rep Boost (-10%)" then return 0.9
    end
    return 1.0
end

local function applyPricingStrategy(snap)
    local mul = getPricingMultiplier()
    if math.abs(mul - 1.0) < 0.001 then
        local needFair = false
        for _, row in ipairs(snap.priceRows or {}) do
            if row.price ~= row.fair then needFair = true break end
        end
        if needFair then
            sendAction("priceFairAll", {})
        end
        return
    end
    for _, row in ipairs(snap.priceRows or {}) do
        local target = math.clamp(math.round((row.fair * mul) / 500) * 500, GameConfig.PRICE_MIN or 1000, GameConfig.PRICE_MAX or 150000)
        if row.price ~= target then
            sendAction("priceSet", { kind = row.kind, star = row.star, value = target })
        end
    end
end

local function getSortedFreeDeskUids(snap)
    local lot = getLotModel()
    local objs = lot and lot:FindFirstChild("Objects")
    local numToUid = {}
    if objs then
        for _, o in ipairs(objs:GetChildren()) do
            local num = o:GetAttribute("Num")
            local uid = o:GetAttribute("Uid")
            if num and uid then numToUid[num] = uid end
        end
    end
    local free = {}
    for _, st in ipairs(snap.stations or {}) do
        if st.complete and not st.broken and not st.busy then
            table.insert(free, {
                num = st.num,
                uid = numToUid[st.num],
                mode = st.mode or "pc",
                stars = st.stars or 1,
                fair = st.fair or 0,
            })
        end
    end
    table.sort(free, function(a, b)
        if a.stars ~= b.stars then return a.stars > b.stars end
        return a.fair > b.fair
    end)
    return free
end

task.spawn(function()
    while isAlive() do
        local snap = getSnap()
        if snap then
            local kOn = S_FLAGS.kaitunMode
            local bills = totalDailyBills(snap)
            local income = todayIncomeTotal(snap)
            local net = income - bills
            if not sessionStartMoney then sessionStartMoney = snap.money or 0 end
            local elapsedMin = math.max(0.1, (os.clock() - sessionStartTime) / 60)
            local sessionDelta = (snap.money or 0) - sessionStartMoney
            local perMin = math.floor(sessionDelta / elapsedMin)

            pcall(function()
                statMoney:Set(snap.money or 0)
                statRep:Set(math.floor((snap.rep or 0) * 10 + 0.5) / 10)
                local activeCount = 0
                for _, st in ipairs(snap.stations or {}) do
                    if st.complete and not st.broken then activeCount += 1 end
                end
                statStations:Set(activeCount)
                statSessions:Set(#(snap.sessions or {}))

                local xp = snap.xp or 0
                local xpNext = math.max(1, snap.xpNext or 100)
                xpBar:Set(math.clamp(math.floor((xp / xpNext) * 100), 0, 100))
                xpBar:SetText(string.format("Lv %d (%d/%d XP)", snap.level or 1, xp, xpNext))

                local ratioPct = bills > 0 and math.clamp(math.floor((income / bills) * 100), 0, 100) or 100
                financeBar:Set(ratioPct)
                financeBar:SetText(string.format("Rev %s / Bills %s (%s%s)", fmtMoney(income), fmtMoney(bills), net >= 0 and "+" or "", fmtMoney(net)))

                local planName = (Content.PLAN_BY_ID[snap.internet] and Content.PLAN_BY_ID[snap.internet].name) or tostring(snap.internet)
                local missionTxt = snap.mission and snap.mission.text or "All missions done!"
                local issues = {}
                local hasAc = false
                local lotM = getLotModel()
                if lotM and lotM:FindFirstChild("Objects") then
                    for _, o in ipairs(lotM.Objects:GetChildren()) do
                        if o.Name == "ac_unit" then hasAc = true break end
                    end
                end
                if (snap.level or 1) >= 3 and not hasAc then table.insert(issues, "No AC!") end
                local curP = Content.PLAN_BY_ID[snap.internet]
                if curP and (snap.busyPc or 0) >= curP.cap then table.insert(issues, "Internet Full!") end
                for _, st in ipairs(snap.stations or {}) do
                    if st.broken then table.insert(issues, "Broken St." .. tostring(st.num)) break end
                end
                local diagTxt = (#issues > 0) and table.concat(issues, ", ") or "Optimal"

                statusText:Set(string.format(
                    "Shop: %s | Plan: %s | Zones: %s\nQueue: %d | Orders: %d | Staff: %d (%s/d)\nHub: %d served / %d rejected | Rate: %s/m\nRating Health: %s | Mission: %s",
                    snap.open and "OPEN" or "CLOSED",
                    planName,
                    table.concat(snap.zones or { "A" }, ", "),
                    #(snap.queue or {}),
                    #(snap.orders or {}),
                    #(snap.staff or {}),
                    fmtMoney(snap.bills and snap.bills.salaries or 0),
                    hubServedCount,
                    hubRejectedCount,
                    fmtMoney(perMin),
                    diagTxt,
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

                -- Update WarnetOS live panels
                osNetText:Set(string.format(
                    "Paket Aktif: %s (%d Mbps | Kapasitas %d PC | Aktif %d PC)",
                    planName,
                    curP and (curP.mbps or 0) or 0,
                    curP and (curP.cap or 4) or 4,
                    snap.busyPc or 0
                ))
                osGameText:Set(string.format(
                    "Lisensi Dimiliki: %d / %d Game",
                    #(snap.licenses or {}),
                    #(Content.GAMES or {})
                ))
                local staffNames = {}
                for _, st in ipairs(snap.staff or {}) do
                    table.insert(staffNames, (st.name or "?") .. " (" .. (st.role or "?") .. ")")
                end
                osStaffText:Set(string.format(
                    "Aktif: %d karyawan | Gaji: %s/hari\n%s",
                    #(snap.staff or {}),
                    fmtMoney(snap.bills and snap.bills.salaries or 0),
                    #staffNames > 0 and table.concat(staffNames, ", ") or "Belum ada karyawan."
                ))
                osRoomText:Set("Ruangan Aktif: " .. table.concat(snap.zones or { "A" }, ", "))
                local menuParts = {}
                for _, m in ipairs(snap.menu or {}) do
                    if m.hasAppliance then
                        table.insert(menuParts, (m.name or m.id) .. ": " .. tostring(m.stock or 0))
                    end
                end
                osMenuText:Set(#menuParts > 0 and table.concat(menuParts, " | ") or "Belum ada alat kafe terpasang.")
                local inc = (snap.today and snap.today.income) or {}
                local bl = snap.bills or {}
                osFinanceText:Set(string.format(
                    "Pemasukan: Billing %s | Kafe %s | Tip %s | Iklan %s\nTagihan/hari: Sewa %s | Listrik %s | Net %s | Gaji %s\nNet Hari Ini: %s%s",
                    fmtMoney(inc.billing or 0), fmtMoney(inc.food or 0), fmtMoney(inc.tip or 0), fmtMoney(inc.ads or 0),
                    fmtMoney(bl.rent or 0), fmtMoney(bl.power or 0), fmtMoney(bl.internet or 0), fmtMoney(bl.salaries or 0),
                    net >= 0 and "+" or "", fmtMoney(net)
                ))
            end)

            if (S_FLAGS.autoOfflineClaim or kOn) and snap.offline and (snap.offline.money or 0) > 0 then
                sendAction("offlineClaim", {})
            end

            if (S_FLAGS.autoDayContinue or kOn) then
                local w = findWindowsRef()
                if w and w.modal and w.modal.Parent and w.closeModal then
                    pcall(function() w:closeModal() end)
                    sendAction("dayContinue", {})
                end
            end

            if (S_FLAGS.autoOpen or kOn) and not snap.open then
                local hour = math.min(1440, (LocalPlayer:GetAttribute("ClockBase") or 480) + (workspace:GetServerTimeNow() - (LocalPlayer:GetAttribute("ClockT0") or 0)) * (LocalPlayer:GetAttribute("ClockRate") or 0)) / 60
                if hour >= GameConfig.OPEN_HOUR and hour < GameConfig.CLOSE_HOUR - 1 then
                    sendAction("setOpen", { open = true })
                end
            end

            if S_FLAGS.autoHomeOpen and GameConfig.homeTabOpen(snap.zones) and not snap.homeOpen then
                sendAction("homeOpen", { open = true })
            end

            -- Customer Priority, Min-Hours Rejection & Platform-Matched VIP Seat Routing
            if (S_FLAGS.autoServeQueue or kOn) and snap.queue and #snap.queue > 0 then
                local now = os.clock()
                for cid, ts in pairs(recentHandledCust) do
                    if now - ts > 30 then recentHandledCust[cid] = nil end
                end
                local eligible = {}
                for _, cust in ipairs(snap.queue) do
                    if cust and cust.id and (not recentHandledCust[cust.id] or now - recentHandledCust[cust.id] > 1.8) then
                        local hrs = tonumber(cust.hours) or 1
                        if S_FLAGS.rejectLowHours and hrs < S_FLAGS.minCustomerHours then
                            recentHandledCust[cust.id] = now
                            hubRejectedCount += 1
                            sendAction("reject", { id = cust.id })
                            if logActivityFn then logActivityFn(string.format("[REJECT] %s (%dh < %dh min)", tostring(cust.name or cust.id), hrs, S_FLAGS.minCustomerHours)) end
                        else
                            table.insert(eligible, cust)
                        end
                    end
                end

                if #eligible > 0 then
                    if S_FLAGS.priorityHours then
                        table.sort(eligible, function(a, b)
                            local ha, hb = tonumber(a.hours) or 1, tonumber(b.hours) or 1
                            if ha ~= hb then return ha > hb end
                            return (tonumber(a.pat) or 1) < (tonumber(b.pat) or 1)
                        end)
                    end
                    local freeDesks = getSortedFreeDeskUids(snap)
                    local usedDesk = {}
                    for _, cust in ipairs(eligible) do
                        local wantMode = cust.mode or cust.want or cust.platform
                        local matchedSlot = nil
                        for idx, slot in ipairs(freeDesks) do
                            if not usedDesk[idx] and (not wantMode or slot.mode == wantMode) then
                                usedDesk[idx] = true
                                matchedSlot = slot
                                break
                            end
                        end
                        if matchedSlot then
                            recentHandledCust[cust.id] = now
                            hubServedCount += 1
                            if S_FLAGS.vipSeatRouting and matchedSlot.uid then
                                sendAction("assign", { id = cust.id, desk = matchedSlot.uid })
                            else
                                sendAction("assign", { desk = "auto", id = cust.id })
                                sendAction("serveQueued", { id = cust.id })
                            end
                        elseif #freeDesks > 0 then
                            -- Safe fallback to server auto-assign so queue never stalls on mismatched platform
                            recentHandledCust[cust.id] = now
                            sendAction("assign", { desk = "auto", id = cust.id })
                        end
                    end
                end
            end

            if (S_FLAGS.autoFairPrice or kOn) and os.clock() - lastFairCheck > 4 then
                lastFairCheck = os.clock()
                applyPricingStrategy(snap)
            end

            if (S_FLAGS.autoRestock or kOn) and os.clock() - lastRestockCheck > 3 then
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

            if S_FLAGS.smartEnabled or kOn then
                pcall(runSmartStep, false)
            end
        end

        updateOpsBar(snap)
        clampWindow(false)
        task.wait(0.35)
    end
end)

-- Dedicated World-Walking Worker (Lot Maintenance ALWAYS takes priority over Town runs)
local function doLotMaintenance(snap)
    local kOn = S_FLAGS.kaitunMode
    local lot = getLotModel()
    if not lot then return false end
    local didWork = false
    local objs = lot:FindFirstChild("Objects")
    if objs then
        for _, o in ipairs(objs:GetChildren()) do
            if not isAlive() then break end
            if (S_FLAGS.autoClean or kOn) and string.sub(o.Name, 1, 6) == "trash_" then
                local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                if p and p.Enabled then
                    if triggerPrompt(p, true) then
                        didWork = true
                        task.wait(0.22)
                    end
                end
            end
            if S_FLAGS.autoRepair or kOn then
                local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                if p and p.Enabled and (string.find(p.ActionText or "", "Perbaiki", 1, true) or string.find(p.ObjectText or "", "Perbaiki", 1, true)) then
                    if triggerPrompt(p, true) then
                        didWork = true
                        task.wait(0.22)
                    end
                end
            end
        end
    end

    -- Deliver held food even if orders list updated, or cook/pickup across ALL active orders
    if (S_FLAGS.autoCookDeliver or kOn) then
        if snap.holding then
            local people = lot:FindFirstChild("People")
            if people then
                for _, npc in ipairs(people:GetChildren()) do
                    local p = npc:FindFirstChildWhichIsA("ProximityPrompt", true)
                    if p and p.Enabled and (string.find(p.ActionText or "", "Antar", 1, true) or string.find(p.ObjectText or "", "Antar", 1, true)) then
                        if triggerPrompt(p, true) then
                            didWork = true
                            task.wait(0.25)
                        end
                        break
                    end
                end
            end
        elseif snap.orders and #snap.orders > 0 and objs then
            -- First check if any cooked item is ready to pick up ("Ambil")
            local targetPrompt, isCook, prepTime = nil, false, 1.5
            for _, o in ipairs(objs:GetChildren()) do
                local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                if p and p.Enabled then
                    local actTxt = (p.ActionText or "") .. " " .. (p.ObjectText or "")
                    if string.find(actTxt, "Ambil", 1, true) then
                        targetPrompt = p
                        isCook = false
                        break
                    end
                end
            end
            -- Otherwise scan ALL orders for one whose appliance is ready to cook
            if not targetPrompt then
                for _, ord in ipairs(snap.orders) do
                    local foodDef = ord and Content.FOODS[ord.food]
                    if foodDef then
                        for _, o in ipairs(objs:GetChildren()) do
                            if o.Name == foodDef.appliance then
                                local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                                if p and p.Enabled then
                                    local actTxt = (p.ActionText or "") .. " " .. (p.ObjectText or "")
                                    if string.find(actTxt, "Buat", 1, true) or string.find(actTxt, foodDef.name, 1, true) then
                                        targetPrompt = p
                                        isCook = true
                                        prepTime = foodDef.prep or 1.5
                                        break
                                    end
                                end
                            end
                        end
                    end
                    if targetPrompt then break end
                end
            end
            if targetPrompt and triggerPrompt(targetPrompt, true) then
                didWork = true
                if isCook then
                    task.wait(math.min(6, prepTime + 0.5))
                else
                    task.wait(0.25)
                end
            end
        end
    end
    return didWork
end

task.spawn(function()
    while isAlive() do
        local snap = getSnap()
        if snap then
            local kOn = S_FLAGS.kaitunMode
            local busyLot = doLotMaintenance(snap)
            if not busyLot then
                -- Mission m13 ("Kunjungi Toko Komputer Jaya") & m14 ("Kunjungi kelima toko kota")
            if (S_FLAGS.autoMissions or kOn) and snap.mission then
                local mid = snap.mission.id
                if mid == "m13" and not missionVisitedStores.computer then
                    local pos, p = getTownStorePos("computer")
                    if pos and safeWalkTo(pos, 6, 30) then
                        missionVisitedStores.computer = true
                        if p then triggerPrompt(p, false) end
                        task.wait(0.5)
                    end
                elseif mid == "m14" then
                    for _, sId in ipairs({ "computer", "furniture", "decor", "kitchen", "minimart" }) do
                        if not missionVisitedStores[sId] then
                            local pos, p = getTownStorePos(sId)
                            if pos and safeWalkTo(pos, 6, 30) then
                                missionVisitedStores[sId] = true
                                if p then triggerPrompt(p, false) end
                                task.wait(0.5)
                            end
                            break
                        end
                    end
                end
            end

            if S_FLAGS.autoCards and snap.life and snap.life.cardsOut and #snap.life.cardsOut > 0 then
                local c = snap.life.cardsOut[1]
                local spot = LifeSpots.HIDE_SPOTS[c.spot + 1]
                if spot and safeWalkTo(Vector3.new(spot.x * S, spot.y * S, spot.z * S), 6, 30) then
                    sendAction("card", { id = c.card })
                    task.wait(0.35)
                end
            end

            if (S_FLAGS.autoGifts or kOn) and snap.life and snap.life.gifts and #snap.life.gifts > 0 then
                local g = snap.life.gifts[1]
                local spot = LifeSpots.HIDE_SPOTS[g.spot + 1]
                if spot and safeWalkTo(Vector3.new(spot.x * S, spot.y * S, spot.z * S), 6, 30) then
                    sendAction("gift", { id = g.id })
                    task.wait(0.35)
                end
            end

            if S_FLAGS.autoQuests and snap.life then
                local active = snap.life.active
                if not active and snap.life.offers and #snap.life.offers > 0 then
                    sendAction("accept", { id = snap.life.offers[1].id })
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

            if S_FLAGS.autoTownRare and snap.shops and snap.shops.shelves and (os.clock() - lastTownRareCheck > 4) then
                lastTownRareCheck = os.clock()
                for storeId, shelf in pairs(snap.shops.shelves) do
                    if type(shelf) == "table" then
                        for itemId, qty in pairs(shelf) do
                            local item = Catalog.BY_ID[itemId]
                            if item and qty > 0 and (item.rarity == "langka" or item.rarity == "sangat_langka") and (snap.level or 1) >= (item.level or 1) then
                                local discPrice = math.floor(item.price * 0.9)
                                if (snap.money or 0) - effectiveReserve(snap) >= discPrice then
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
            if S_FLAGS.autoWarungBuffs and (os.clock() - lastBuffCheck > 10) then
                lastBuffCheck = os.clock()
                local cfg = WARUNG_BUFF_MAP[S_FLAGS.warungBuffChoice]
                if cfg and (snap.money or 0) - effectiveReserve(snap) >= cfg.price then
                    local hasBuff = false
                    for _, b in ipairs((snap.life and snap.life.buffs) or {}) do
                        if b.id == cfg.buff or b.buff == cfg.buff then
                            hasBuff = true
                            break
                        end
                    end
                    if not hasBuff then
                        local wPos = getWarungPos(cfg.warung)
                        if wPos and safeWalkTo(wPos, 7, 30) then
                            sendAction("eat", { warung = cfg.warung, item = cfg.item })
                            notify("Auto Buff", "Ate " .. cfg.item .. " for " .. cfg.buff .. " buff!")
                            task.wait(0.4)
                        end
                    end
                end
            end

            end -- closes `if not busyLot then`
        end

        task.wait(0.4)
    end
end)

notify("Warnetopia Hub v4.0", "Ops Mini-HUD, Smart ROI Engine & Anti-Stuck Watchdogs aktif.")
