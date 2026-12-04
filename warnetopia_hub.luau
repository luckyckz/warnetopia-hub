-- Warnetopia Hub v5.4 | Studio UI, Smart ROI, Rare Auto-Equip, Tween & Desync
-- Dibuat oleh: Aripaja

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local LogService = game:GetService("LogService")
local VirtualUser = game:GetService("VirtualUser")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")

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

-- Safe movement & configurable tween speed (smooth / turbo burst / MOVE_GUARD safe)
local S_FLAGS
local movingLock = false
local movingLockSince = 0
local walkCancel = false

local function stopWalking()
    walkCancel = true
    movingLock = false
end

local function hasFastBuff(snap)
    for _, b in ipairs((snap and snap.life and snap.life.buffs) or {}) do
        if b.id == "fast" or b.buff == "fast" then
            return true
        end
    end
    return false
end

local function resolveTweenSpeed()
    local mode = (S_FLAGS and S_FLAGS.tweenMode) or "Custom Speed (Slider)"
    local custom = tonumber(S_FLAGS and S_FLAGS.tweenSpeed) or 28
    local baseSafe = (GameConfig.PLAYER_SPEED or 3.6) * S * ((GameConfig.MOVE_GUARD and GameConfig.MOVE_GUARD.margin or 1.3) - 0.04)
    if hasFastBuff(getSnap()) then
        baseSafe = baseSafe * 1.32
    end
    if mode == "Safe Anti-Rubberband" then
        return math.max(15.8, baseSafe), false
    elseif mode == "Turbo Burst (Anti-Rubberband)" then
        return math.clamp(custom, 12, 120), true
    end
    return math.clamp(custom, 12, 120), false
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
    local curPos = hrp.Position
    local targetY = math.max(3.1, targetPos.Y + 3.0)
    local settleUntil = 0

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
            local speed, burstMode = resolveTweenSpeed()
            -- Detect server rubberband & brief micro-settle in burst mode instead of looping forever
            if (curHrp.Position - curPos).Magnitude > 11 then
                curPos = curHrp.Position
                if burstMode then
                    settleUntil = os.clock() + 0.32
                end
            end
            if os.clock() < settleUntil then
                return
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
            -- Allow short in-room hops inside MOVE_GUARD burst allowance to snap fast cleanly
            local effSpeed = speed
            if burstMode and distXZ <= 14 then
                effSpeed = math.max(speed, 45)
            end
            local step = math.min(distXZ, effSpeed * math.min(dt, 0.1))
            local dir = deltaXZ.Unit
            local nextY = curPos.Y + (targetY - curPos.Y) * math.min(1, dt * 8)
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
        -- Respect each prompt's MaxActivationDistance so server never silently drops out-of-range triggers
        local maxD = math.max(5, tonumber(prompt.MaxActivationDistance) or 8)
        local dist = (hrp.Position - pos).Magnitude
        if dist > (maxD - 1.5) then
            if not walkIfFar then return false end
            if not safeWalkTo(pos, math.min(4.5, maxD - 2.5), 25) then return false end
            task.wait(0.08)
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

local function findPoseForItem(itemId, view, aestheticOnly)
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

    if not aestheticOnly and noPoseUntil[itemId] and os.clock() < noPoseUntil[itemId] then
        return nil
    end

    if item.place == "wall" then
        for _, surf in ipairs(view.surfaces) do
            if view.owned[surf.zid] then
                -- Even 1.6-unit spacing along walls so AC & decor look neat, not jammed together
                for _, step in ipairs({ 1.6, 0.8 }) do
                    for c = surf.a + 0.65, surf.b - 0.65, step do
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
        end
        if not aestheticOnly then noPoseUntil[itemId] = os.clock() + 8 end
        return nil
    end

    local sampleChair = Catalog.BY_ID.chair_plastic
    local checks = 0
    local function tryCandidate(x, zc, r, f)
        -- Keep entrance lane + operator counter + front-to-back corridor wide open so server pathfinding never blocks
        local nearLane = (f == 1 and x < 4.75 and zc < 5.75)
        if nearLane or isSpotBlocked(x, zc, f) then return nil end
        local candPose = { x = x, z = zc, r = r, f = (f > 1) and f or nil }
        local k = poseKey(itemId, candPose)
        if blockedPoseUntil[k] and os.clock() < blockedPoseUntil[k] then return nil end
        checks += 1
        if checks % 40 == 0 then
            task.wait()
            if not isAlive() then return nil end
        end
        local ok = PlaceLogic.validate(itemId, { x = x, z = zc, r = r, f = f }, view)
        if ok and item.kind == "desk" and sampleChair then
            local fakeDesk = { id = itemId, x = x, z = zc, r = r, f = f, uid = "__cand__" }
            local seatOk = PlaceLogic.socket(sampleChair, fakeDesk, view)
            if not (seatOk and seatOk.ok) then ok = false end
        end
        return ok and candPose or nil
    end

    -- Helper: check if an edge of zone z is a REAL outer wall (not an open seam to another owned zone)
    local function isZoneOwnedAt(px, pz, f)
        local zAt = PlaceLogic.zoneAt(px, pz, f)
        return zAt ~= nil and view.owned[zAt] == true
    end

    -- PASS 1: Aesthetic Cybercafe Layout (outer-wall aware + wide nav-safe corridors)
    local preset = S_FLAGS.layoutPreset or "Cybercafe Baris Lurus"
    for _, zId in ipairs((snap and snap.zones) or { "A" }) do
        local z = Content.ZONE_BY_ID[zId]
        if z and not z.outdoor then
            local f = z.floor or 1
            local midX = (z.x0 + z.x1) * 0.5
            local midZ = (z.z0 + z.z1) * 0.5
            local backIsWall = not isZoneOwnedAt(midX, z.z1 + 0.5, f)
            local rightIsWall = not isZoneOwnedAt(z.x1 + 0.5, midZ, f)
            local leftIsWall = not isZoneOwnedAt(z.x0 - 0.5, midZ, f)
            local frontIsWall = not isZoneOwnedAt(midX, z.z0 - 0.5, f)

            if item.kind == "desk" then
                -- 1a. Real Back Outer Wall (facing wall, neat 1.9 spacing so chairs & paths stay wide open)
                if backIsWall then
                    for x = z.x1 - 1.25, z.x0 + 1.25, -1.9 do
                        local p = tryCandidate(x, z.z1 - 0.75, 0, f)
                        if p then return p end
                    end
                end
                -- 1b. Real Right Outer Wall
                if rightIsWall then
                    local zStart = backIsWall and (z.z1 - 2.5) or (z.z1 - 1.25)
                    for zc = zStart, z.z0 + 1.25, -1.9 do
                        local p = tryCandidate(z.x1 - 0.75, zc, -math.pi / 2, f)
                        if p then return p end
                    end
                end
                -- 1c. Real Left Outer Wall
                if leftIsWall then
                    local zStart = backIsWall and (z.z1 - 2.5) or (z.z1 - 1.25)
                    for zc = zStart, z.z0 + 1.25, -1.9 do
                        local p = tryCandidate(z.x0 + 0.75, zc, math.pi / 2, f)
                        if p then return p end
                    end
                end
                -- 1d. Real Front Outer Wall (in side zones like C/E away from entrance)
                if frontIsWall and preset == "Tepi Dinding Semua" then
                    for x = z.x1 - 1.25, z.x0 + 1.25, -1.9 do
                        local p = tryCandidate(x, z.z0 + 0.75, math.pi, f)
                        if p then return p end
                    end
                end
                -- 1e. Interior Rows with generous 3.25 walking aisle (prevents server 'jalur pelanggan tertutup')
                local xLeft = leftIsWall and (z.x0 + 2.5) or (z.x0 + 1.25)
                local xRight = rightIsWall and (z.x1 - 2.5) or (z.x1 - 1.25)
                local zTop = backIsWall and (z.z1 - 3.5) or (z.z1 - 1.5)
                if preset == "Back-to-Back Island" then
                    for zc = zTop, z.z0 + 2.0, -3.5 do
                        for x = xRight, xLeft, -1.9 do
                            local p = tryCandidate(x, zc, 0, f) or tryCandidate(x, zc - 1.1, math.pi, f)
                            if p then return p end
                        end
                    end
                else
                    -- Cybercafe Baris Lurus: uniform facing rows with wide 3.25 walking aisles
                    for zc = zTop, z.z0 + 1.5, -3.25 do
                        for x = xRight, xLeft, -1.9 do
                            local p = tryCandidate(x, zc, 0, f)
                            if p then return p end
                        end
                    end
                end
            else
                -- Appliances, Trash Bins & Floor Decor hug REAL outer walls/corners only (never pinch walkways)
                if frontIsWall then
                    for x = z.x0 + 0.75, z.x1 - 0.75, 1.35 do
                        local p = tryCandidate(x, z.z0 + 0.65, math.pi, f)
                        if p then return p end
                    end
                end
                if rightIsWall then
                    for zc = z.z0 + 0.85, z.z1 - 0.85, 1.35 do
                        local p = tryCandidate(z.x1 - 0.65, zc, -math.pi / 2, f)
                        if p then return p end
                    end
                end
                if leftIsWall then
                    for zc = z.z0 + 0.85, z.z1 - 0.85, 1.35 do
                        local p = tryCandidate(z.x0 + 0.65, zc, math.pi / 2, f)
                        if p then return p end
                    end
                end
                if backIsWall then
                    for x = z.x0 + 0.75, z.x1 - 0.75, 1.35 do
                        local p = tryCandidate(x, z.z1 - 0.65, 0, f)
                        if p then return p end
                    end
                end
            end
        end
    end

    if aestheticOnly then return nil end

    -- PASS 2: Clean 1.0-grid fallback (never chaotic 0.5 jagged offsets)
    local rots = { 0, -math.pi / 2, math.pi / 2, math.pi }
    for _, zId in ipairs((snap and snap.zones) or { "A" }) do
        local z = Content.ZONE_BY_ID[zId]
        if z and not z.outdoor then
            local f = z.floor or 1
            for zc = z.z1 - 0.75, z.z0 + 0.75, -1.0 do
                for x = z.x1 - 0.75, z.x0 + 0.75, -1.0 do
                    for _, r in ipairs(rots) do
                        local p = tryCandidate(x, zc, r, f)
                        if p then return p end
                    end
                end
            end
        end
    end
    noPoseUntil[itemId] = os.clock() + 10
    return nil
end

local function findWallPoseInZone(itemId, view, targetZoneId)
    local item = Catalog.BY_ID[itemId]
    if not item or not view or item.place ~= "wall" then return nil end
    for _, surf in ipairs(view.surfaces) do
        if view.owned[surf.zid] and (not targetZoneId or surf.zid == targetZoneId) then
            for _, step in ipairs({ 1.5, 0.75 }) do
                for c = surf.a + 0.6, surf.b - 0.6, step do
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
    end
    return nil
end

local function getZonesMissingAc(snap, view)
    local cooledZones = {}
    if view and view.objects then
        for _, rec in pairs(view.objects) do
            if rec.id == "ac_unit" then
                local zId = PlaceLogic.zoneAt(rec.x or 0, rec.z or 0, rec.f or 1)
                if zId then cooledZones[zId] = true end
            end
        end
    end
    local missing = {}
    for _, zId in ipairs((snap and snap.zones) or { "A" }) do
        local z = Content.ZONE_BY_ID[zId]
        if z and not z.outdoor and not cooledZones[zId] then
            table.insert(missing, zId)
        end
    end
    return missing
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

local function effectiveTier(item)
    if not item then return 0 end
    if item.tier then return item.tier end
    if item.comfort then return item.comfort end
    if item.kind == "desk" then
        return (item.price >= 300000 and 3) or (item.price >= 120000 and 2) or 1
    end
    return 0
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
        local ta, tb = effectiveTier(a), effectiveTier(b)
        if ta ~= tb then
            return ta > tb
        end
        return (a.price or 0) > (b.price or 0)
    end)
    return list
end

local function isRareItem(item)
    if not item then return false end
    if Catalog.isMahakarya and Catalog.isMahakarya(item.id) then return true end
    return item.rarity == "langka" or item.rarity == "sangat_langka" or item.secret == true
end

local function itemScore(item)
    if not item then return 0 end
    local rareBonus = (Catalog.isMahakarya and Catalog.isMahakarya(item.id) and 3000000)
        or (item.rarity == "sangat_langka" and 2000000)
        or (item.rarity == "langka" and 1000000)
        or (item.secret and 1500000)
        or 0
    return effectiveTier(item) * 10000000 + rareBonus + (item.price or 0)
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
S_FLAGS = {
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
    smartMode = "All-in-One Adaptive (Mix Semua)",
    useManualReserve = false,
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
    upSeats = true,
    upUnits = true,
    upDisplays = true,
    upPeripherals = true,
    autoSellReplaced = true,
    prioritizeSeats = false,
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
    uiLayoutMode = "Auto (Responsive)",
    layoutPreset = "Cybercafe Baris Lurus",
    noTexture = false,
    disable3DRender = false,
    hideCrowds = false,
    fpsCap = 60,
    espLife = false,
    espTasks = false,
    tweenMode = "Custom Speed (Slider)",
    tweenSpeed = 28,
    autoReturnBase = false,
    desyncEnabled = false,
    walkSpeed = 12.6,
    antiAfk = true,
}

-- =========================================================
-- WARNETOPIA STUDIO UI (v6.0 Bespoke Engine — Smoked Charcoal)
-- Palette: Smoked Charcoal #141518 / #1E2025 + Warm Amber #C8955A
-- =========================================================
local THEME = {
    Bg = Color3.fromRGB(18, 19, 22),        -- #121316 (outer shell)
    Sidebar = Color3.fromRGB(27, 29, 34),   -- #1B1D22 (floating sidebar panel)
    Header = Color3.fromRGB(27, 29, 34),    -- #1B1D22 (floating top bar)
    Card = Color3.fromRGB(30, 32, 38),      -- #1E2026 (solid matte card)
    Control = Color3.fromRGB(40, 43, 50),   -- #282B32 (inputs / buttons / inactive)
    Hover = Color3.fromRGB(52, 56, 65),     -- #343841 (hover / active pill)
    Border = Color3.fromRGB(72, 77, 88),    -- #484D58 (crisp hairline stroke)
    Accent = Color3.fromRGB(184, 134, 78),  -- #B8864E (Warm Amber CTA / active)
    AccentHi = Color3.fromRGB(217, 168, 108),-- #D9A86C (Warm Sand highlight)
    Text = Color3.fromRGB(243, 244, 246),   -- #F3F4F6 (high contrast primary)
    Muted = Color3.fromRGB(156, 163, 175),  -- #9CA3AF (secondary labels)
    Emerald = Color3.fromRGB(52, 211, 153), -- #34D399 (real active/done state)
    Amber = Color3.fromRGB(245, 158, 11),   -- #F59E0B (real warning/hold state)
    Crimson = Color3.fromRGB(239, 68, 68),  -- #EF4444 (close/destructive)
}

local function tw(inst, props, dur)
    pcall(function()
        TweenService:Create(inst, TweenInfo.new(dur or 0.14, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), props):Play()
    end)
end

local function fmtCompact(v, prefix, suffix)
    prefix = prefix or ""
    suffix = suffix or ""
    local n = tonumber(v)
    if not n then return prefix .. tostring(v) .. suffix end
    local absN = math.abs(n)
    local sign = n < 0 and "-" or ""
    if absN >= 1e9 then return string.format("%s%s%.2fB%s", sign, prefix, absN / 1e9, suffix)
    elseif absN >= 1e6 then return string.format("%s%s%.2fM%s", sign, prefix, absN / 1e6, suffix)
    elseif absN >= 1e4 then return string.format("%s%s%.1fK%s", sign, prefix, absN / 1e3, suffix)
    elseif math.floor(n) == n then return sign .. prefix .. tostring(math.floor(absN)) .. suffix
    else return string.format("%s%s%.1f%s", sign, prefix, absN, suffix)
    end
end

local function createStudioWindow(opts)
    if setthreadidentity then pcall(setthreadidentity, 8) end
    local guiParent = (gethui and gethui()) or game:GetService("CoreGui")
    local old = guiParent:FindFirstChild("WarnetopiaStudioUI")
    if old then pcall(function() old:Destroy() end) end

    local sg = Instance.new("ScreenGui")
    sg.Name = "WarnetopiaStudioUI"
    sg.ResetOnSpawn = false
    sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    sg.Parent = guiParent

    -- Config persistence (JSON via writefile/readfile)
    local cfgFolder = (opts.configuration and opts.configuration.folderName) or "WarnetopiaHub"
    local cfgFile = cfgFolder .. "/" .. ((opts.configuration and opts.configuration.fileName) or "config_v5") .. ".json"
    local savedCfg = {}
    local flagSetters = {}
    local flagValues = {}

    pcall(function()
        if isfile and readfile and isfile(cfgFile) then
            local raw = readfile(cfgFile)
            local decoded = HttpService:JSONDecode(raw)
            if type(decoded) == "table" then savedCfg = decoded end
        end
    end)

    local function saveConfig()
        pcall(function()
            if not writefile then return end
            if makefolder and isfolder and not isfolder(cfgFolder) then makefolder(cfgFolder) end
            writefile(cfgFile, HttpService:JSONEncode(flagValues))
        end)
    end

    -- Responsive Layout State (single table to preserve Luau local registers)
    local uiState = {
        mode = "desktop",
        groups = {},
        statCards = {},
        toggleRows = {},
        buttons = {},
        pages = {},
    }

    -- Main Window Frame (Smoked Charcoal floating shell, subtle translucency on shell only)
    local main = Instance.new("Frame")
    main.Name = "MainWindow"
    main.AnchorPoint = Vector2.new(0.5, 0.5)
    main.Position = UDim2.fromScale(0.5, 0.5)
    main.Size = UDim2.fromOffset(720, 480)
    main.BackgroundColor3 = THEME.Bg
    main.BackgroundTransparency = 0.08
    main.BorderSizePixel = 0
    main.ClipsDescendants = true
    main.Active = true
    main.Parent = sg
    Instance.new("UICorner", main).CornerRadius = UDim.new(0, 14)
    local mainStroke = Instance.new("UIStroke", main)
    mainStroke.Color = THEME.Border
    mainStroke.Transparency = 0.35
    mainStroke.Thickness = 1

    -- Top Header (floating dark smoked bar with real quick-filter search)
    local header = Instance.new("Frame")
    header.Name = "Header"
    header.Size = UDim2.new(1, 0, 0, 46)
    header.BackgroundColor3 = THEME.Header
    header.BackgroundTransparency = 0.05
    header.BorderSizePixel = 0
    header.Parent = main

    local hDiv = Instance.new("Frame")
    hDiv.Size = UDim2.new(1, 0, 0, 1)
    hDiv.Position = UDim2.new(0, 0, 1, -1)
    hDiv.BackgroundColor3 = THEME.Border
    hDiv.BackgroundTransparency = 0.45
    hDiv.BorderSizePixel = 0
    hDiv.Parent = header

    local titleLbl = Instance.new("TextLabel")
    titleLbl.Position = UDim2.fromOffset(14, 7)
    titleLbl.Size = UDim2.new(0.45, 0, 0, 18)
    titleLbl.BackgroundTransparency = 1
    titleLbl.TextXAlignment = Enum.TextXAlignment.Left
    titleLbl.TextTruncate = Enum.TextTruncate.AtEnd
    titleLbl.Font = Enum.Font.GothamBold
    titleLbl.TextSize = 14
    titleLbl.TextColor3 = THEME.Text
    titleLbl.Text = opts.name or "Warnetopia Hub"
    titleLbl.Parent = header

    local subLbl = Instance.new("TextLabel")
    subLbl.Position = UDim2.fromOffset(14, 25)
    subLbl.Size = UDim2.new(0.45, 0, 0, 14)
    subLbl.BackgroundTransparency = 1
    subLbl.TextXAlignment = Enum.TextXAlignment.Left
    subLbl.TextTruncate = Enum.TextTruncate.AtEnd
    subLbl.Font = Enum.Font.Gotham
    subLbl.TextSize = 10
    subLbl.TextColor3 = THEME.Muted
    subLbl.Text = opts.subtitle or "v6.0 | RightShift untuk buka/tutup"
    subLbl.Parent = header

    -- Real Quick-Filter Search Box (Timely pill search bar in header; filters current tab live)
    local searchBox = Instance.new("TextBox")
    searchBox.Name = "QuickSearch"
    searchBox.AnchorPoint = Vector2.new(1, 0.5)
    searchBox.Position = UDim2.new(1, -88, 0.5, 0)
    searchBox.Size = UDim2.fromOffset(180, 28)
    searchBox.BackgroundColor3 = THEME.Control
    searchBox.PlaceholderText = "Filter fitur..."
    searchBox.PlaceholderColor3 = THEME.Muted
    searchBox.Text = ""
    searchBox.TextColor3 = THEME.Text
    searchBox.Font = Enum.Font.Gotham
    searchBox.TextSize = 11
    searchBox.TextXAlignment = Enum.TextXAlignment.Left
    searchBox.ClearTextOnFocus = false
    searchBox.BorderSizePixel = 0
    searchBox.Parent = header
    Instance.new("UICorner", searchBox).CornerRadius = UDim.new(1, 0)
    local sbPad = Instance.new("UIPadding", searchBox)
    sbPad.PaddingLeft = UDim.new(0, 12)
    sbPad.PaddingRight = UDim.new(0, 10)
    local sbStroke = Instance.new("UIStroke", searchBox)
    sbStroke.Color = THEME.Border
    sbStroke.Transparency = 0.4
    sbStroke.Thickness = 1

    local function makeHeaderBtn(text, xOffset, bg, hoverBg, onClick)
        local b = Instance.new("TextButton")
        b.AnchorPoint = Vector2.new(1, 0.5)
        b.Position = UDim2.new(1, xOffset, 0.5, 1)
        b.Size = UDim2.fromOffset(30, 28)
        b.BackgroundColor3 = bg
        b.Text = text
        b.TextColor3 = THEME.Text
        b.Font = Enum.Font.GothamBold
        b.TextSize = 12
        b.AutoButtonColor = false
        b.Parent = header
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 7)
        local bs = Instance.new("UIStroke", b)
        bs.Color = THEME.Border
        bs.Thickness = 1
        b.MouseEnter:Connect(function() tw(b, { BackgroundColor3 = hoverBg }, 0.12) end)
        b.MouseLeave:Connect(function() tw(b, { BackgroundColor3 = bg }, 0.12) end)
        b.MouseButton1Down:Connect(function() b.BackgroundColor3 = hoverBg end)
        b.MouseButton1Up:Connect(function() tw(b, { BackgroundColor3 = bg }, 0.12) end)
        b.MouseButton1Click:Connect(onClick)
        return b
    end

    local minBtn = makeHeaderBtn("-", -48, THEME.Control, THEME.Hover, function()
        main.Visible = false
    end)
    local closeBtn = makeHeaderBtn("X", -10, THEME.Control, THEME.Crimson, function()
        main.Visible = false
    end)

    -- Draggable Header
    local dragging, dragStart, startPos
    header.InputBegan:Connect(function(inp)
        if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragStart = inp.Position
            startPos = main.Position
        end
    end)
    trackConn(UserInputService.InputChanged, function(inp)
        if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
            local delta = inp.Position - dragStart
            main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
        end
    end)
    trackConn(UserInputService.InputEnded, function(inp)
        if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
            dragging = false
        end
    end)

    -- RightShift keyboard toggle (R-32)
    trackConn(UserInputService.InputBegan, function(inp, gpe)
        if not gpe and inp.KeyCode == Enum.KeyCode.RightShift then
            main.Visible = not main.Visible
        end
    end)

    -- Body Container
    local body = Instance.new("Frame")
    body.Position = UDim2.fromOffset(0, 46)
    body.Size = UDim2.new(1, 0, 1, -46)
    body.BackgroundTransparency = 1
    body.Parent = main

    -- Left Sidebar (152px)
    local sidebar = Instance.new("Frame")
    sidebar.Size = UDim2.new(0, 152, 1, 0)
    sidebar.BackgroundColor3 = THEME.Sidebar
    sidebar.BorderSizePixel = 0
    sidebar.Parent = body

    local sDiv = Instance.new("Frame")
    sDiv.Size = UDim2.new(0, 1, 1, 0)
    sDiv.Position = UDim2.new(1, -1, 0, 0)
    sDiv.BackgroundColor3 = THEME.Border
    sDiv.BorderSizePixel = 0
    sDiv.Parent = sidebar

    local navScroll = Instance.new("ScrollingFrame")
    navScroll.Size = UDim2.new(1, 0, 1, -28)
    navScroll.BackgroundTransparency = 1
    navScroll.BorderSizePixel = 0
    navScroll.ScrollBarThickness = 2
    navScroll.ScrollBarImageColor3 = THEME.Border
    navScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
    navScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
    navScroll.Parent = sidebar
    local navPad = Instance.new("UIPadding", navScroll)
    navPad.PaddingTop = UDim.new(0, 10)
    navPad.PaddingLeft = UDim.new(0, 8)
    navPad.PaddingRight = UDim.new(0, 8)
    local navList = Instance.new("UIListLayout", navScroll)
    navList.Padding = UDim.new(0, 4)
    navList.SortOrder = Enum.SortOrder.LayoutOrder

    local creditLbl = Instance.new("TextLabel")
    creditLbl.Position = UDim2.new(0, 12, 1, -22)
    creditLbl.Size = UDim2.new(1, -16, 0, 16)
    creditLbl.BackgroundTransparency = 1
    creditLbl.TextXAlignment = Enum.TextXAlignment.Left
    creditLbl.Font = Enum.Font.Gotham
    creditLbl.TextSize = 10
    creditLbl.TextColor3 = THEME.Muted
    creditLbl.Text = "Aripaja | RightShift"
    creditLbl.Parent = sidebar

    -- Pages Container
    local pagesHost = Instance.new("Frame")
    pagesHost.Position = UDim2.fromOffset(152, 0)
    pagesHost.Size = UDim2.new(1, -152, 1, 0)
    pagesHost.BackgroundTransparency = 1
    pagesHost.Parent = body

    -- Toast Notification Stack (bottom-right)
    local toastHost = Instance.new("Frame")
    toastHost.Name = "Toasts"
    toastHost.AnchorPoint = Vector2.new(1, 1)
    toastHost.Position = UDim2.new(1, -16, 1, -16)
    toastHost.Size = UDim2.fromOffset(300, 260)
    toastHost.BackgroundTransparency = 1
    toastHost.Parent = sg
    local toastList = Instance.new("UIListLayout", toastHost)
    toastList.VerticalAlignment = Enum.VerticalAlignment.Bottom
    toastList.Padding = UDim.new(0, 8)

    local winObj = { _main = main, _sg = sg }
    local tabs = {}
    local activeTab = nil

    function winObj:Notify(nOpts)
        pcall(function()
            local children = toastHost:GetChildren()
            local count = 0
            for _, ch in ipairs(children) do
                if ch:IsA("Frame") then count += 1 end
            end
            if count >= 4 then
                for _, ch in ipairs(children) do
                    if ch:IsA("Frame") then ch:Destroy() break end
                end
            end
            local card = Instance.new("Frame")
            card.Size = UDim2.new(1, 0, 0, 54)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = toastHost
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            local st = Instance.new("UIStroke", card)
            st.Color = THEME.Accent
            st.Thickness = 1

            local t1 = Instance.new("TextLabel")
            t1.Position = UDim2.fromOffset(12, 8)
            t1.Size = UDim2.new(1, -24, 0, 16)
            t1.BackgroundTransparency = 1
            t1.TextXAlignment = Enum.TextXAlignment.Left
            t1.Font = Enum.Font.GothamBold
            t1.TextSize = 12
            t1.TextColor3 = THEME.Text
            t1.Text = tostring(nOpts.title or "Info")
            t1.Parent = card

            local t2 = Instance.new("TextLabel")
            t2.Position = UDim2.fromOffset(12, 26)
            t2.Size = UDim2.new(1, -24, 0, 22)
            t2.BackgroundTransparency = 1
            t2.TextXAlignment = Enum.TextXAlignment.Left
            t2.TextWrapped = true
            t2.Font = Enum.Font.Gotham
            t2.TextSize = 11
            t2.TextColor3 = THEME.Muted
            t2.Text = tostring(nOpts.content or "")
            t2.Parent = card

            task.delay(3.2, function()
                if card and card.Parent then
                    tw(card, { BackgroundTransparency = 1 }, 0.18)
                    task.wait(0.2)
                    if card and card.Parent then card:Destroy() end
                end
            end)
        end)
    end

    function winObj:Save()
        saveConfig()
    end

    function winObj:Unload()
        saveConfig()
        if sg and sg.Parent then sg:Destroy() end
    end

    local function applySearchFilter()
        if not activeTab or not activeTab.page then return end
        local q = string.lower((searchBox.Text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
        for _, ch in ipairs(activeTab.page:GetChildren()) do
            if ch:IsA("GuiObject") then
                if q == "" then
                    ch.Visible = true
                else
                    local matched = false
                    if ch:IsA("TextButton") or ch:IsA("TextLabel") then
                        if string.find(string.lower(ch.Text or ""), q, 1, true) then matched = true end
                    end
                    if not matched then
                        for _, desc in ipairs(ch:GetDescendants()) do
                            if (desc:IsA("TextLabel") or desc:IsA("TextButton")) and string.find(string.lower(desc.Text or ""), q, 1, true) then
                                matched = true
                                break
                            end
                        end
                    end
                    ch.Visible = matched
                end
            end
        end
    end
    searchBox:GetPropertyChangedSignal("Text"):Connect(applySearchFilter)

    local function selectTab(tRec)
        local isMob = (uiState.mode == "mobile")
        for _, rec in ipairs(tabs) do
            local isSel = (rec == tRec)
            rec.page.Visible = isSel
            tw(rec.btn, {
                BackgroundColor3 = isSel and THEME.Hover or (isMob and THEME.Control or THEME.Sidebar),
                TextColor3 = isSel and THEME.Text or THEME.Muted,
            }, 0.14)
            rec.btn.Font = isSel and Enum.Font.GothamBold or Enum.Font.GothamMedium
            rec.indicator.Visible = false
        end
        activeTab = tRec
        applySearchFilter()
    end

    local function reflowGroup(gRec)
        local isMob = (uiState.mode == "mobile")
        local n = #gRec.items
        if n == 0 then return end
        local stackVert = gRec.isRow and isMob and (not gRec.keepRowOnMobile) and (n >= 2)
        gRec.layout.FillDirection = (gRec.isRow and not stackVert) and Enum.FillDirection.Horizontal or Enum.FillDirection.Vertical
        gRec.layout.Padding = UDim.new(0, isMob and 6 or 8)
        local pad = isMob and 6 or 8
        for _, item in ipairs(gRec.items) do
            if gRec.isRow and not stackVert then
                local frac = 1 / n
                local pxOff = -math.ceil((pad * (n - 1)) / n)
                item.frame.Size = UDim2.new(frac, pxOff, 0, item.isStat and (isMob and 50 or 56) or (isMob and 40 or 34))
            else
                item.frame.Size = UDim2.new(1, 0, 0, item.isStat and (isMob and 50 or 56) or (isMob and 40 or 34))
            end
        end
    end

    local function applyResponsiveLayout(forceCenter)
        pcall(function()
            local cam = workspace.CurrentCamera
            local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
            if vp.X <= 0 or vp.Y <= 0 then vp = Vector2.new(1280, 720) end

            local forced = S_FLAGS.uiLayoutMode or "Auto (Responsive)"
            local mode = "desktop"
            if forced == "Mobile Compact" then
                mode = "mobile"
            elseif forced == "Tablet" then
                mode = "tablet"
            elseif forced == "Desktop" then
                mode = "desktop"
            else
                if vp.X < 700 or vp.Y < 470 then
                    mode = "mobile"
                elseif vp.X < 940 or vp.Y < 560 then
                    mode = "tablet"
                else
                    mode = "desktop"
                end
            end
            uiState.mode = mode
            local isMob = (mode == "mobile")
            local isTab = (mode == "tablet")

            -- 1. Window size & safe-area positioning (never overflows phone or overlaps Ops Bar)
            local opsReserve = S_FLAGS.showOpsBar and (isMob and 44 or 52) or 12
            local winW, winH
            if isMob then
                winW = math.floor(math.clamp(vp.X - 16, 280, 560))
                winH = math.floor(math.clamp(vp.Y - opsReserve - 14, 210, 410))
            elseif isTab then
                winW = math.floor(math.clamp(vp.X - 28, 560, 680))
                winH = math.floor(math.clamp(vp.Y - opsReserve - 20, 340, 445))
            else
                winW = math.min(720, math.floor(vp.X - 32))
                winH = math.min(480, math.floor(vp.Y - opsReserve - 24))
            end
            main.Size = UDim2.fromOffset(winW, winH)

            if forceCenter or isMob then
                local centerY = math.floor(opsReserve + (vp.Y - opsReserve) * 0.5)
                centerY = math.clamp(centerY, math.floor(opsReserve + winH * 0.5 + 2), math.max(math.floor(opsReserve + winH * 0.5 + 2), math.floor(vp.Y - winH * 0.5 - 6)))
                main.Position = UDim2.new(0.5, 0, 0, centerY)
            end

            -- 2. Header compact scaling
            local hdrH = isMob and 38 or 46
            header.Size = UDim2.new(1, 0, 0, hdrH)
            body.Position = UDim2.fromOffset(0, hdrH)
            body.Size = UDim2.new(1, 0, 1, -hdrH)
            titleLbl.TextSize = isMob and 13 or 14
            local hideSub = isMob and (winW < 420)
            subLbl.Visible = not hideSub
            titleLbl.Position = hideSub and UDim2.fromOffset(12, 10) or UDim2.fromOffset(14, isMob and 4 or 7)
            subLbl.Position = UDim2.fromOffset(14, isMob and 20 or 25)
            subLbl.TextSize = isMob and 10 or 11
            local hbSz = isMob and 30 or 28
            minBtn.Size = UDim2.fromOffset(hbSz, hbSz)
            closeBtn.Size = UDim2.fromOffset(hbSz, hbSz)
            minBtn.Position = UDim2.new(1, -(hbSz + 18), 0.5, 0)
            closeBtn.Position = UDim2.new(1, -10, 0.5, 0)
            local showSearch = (winW >= 460)
            searchBox.Visible = showSearch
            if showSearch then
                local sw = isMob and 126 or (isTab and 155 or 190)
                searchBox.Size = UDim2.fromOffset(sw, isMob and 26 or 28)
                searchBox.Position = UDim2.new(1, -(hbSz * 2 + 28), 0.5, 0)
            end

            -- 3. Navigation Reflow: horizontal pill strip on Mobile, narrower rail on Tablet, full rail on Desktop
            if isMob then
                local navH = 40
                sidebar.Size = UDim2.new(1, 0, 0, navH)
                sidebar.Position = UDim2.fromOffset(0, 0)
                sDiv.Size = UDim2.new(1, 0, 0, 1)
                sDiv.Position = UDim2.new(0, 0, 1, -1)
                creditLbl.Visible = false

                navScroll.Size = UDim2.new(1, 0, 1, -1)
                navScroll.ScrollingDirection = Enum.ScrollingDirection.X
                navScroll.AutomaticCanvasSize = Enum.AutomaticSize.X
                navScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
                navScroll.ScrollBarThickness = 0
                navPad.PaddingTop = UDim.new(0, 5)
                navPad.PaddingBottom = UDim.new(0, 5)
                navPad.PaddingLeft = UDim.new(0, 8)
                navPad.PaddingRight = UDim.new(0, 8)
                navList.FillDirection = Enum.FillDirection.Horizontal
                navList.VerticalAlignment = Enum.VerticalAlignment.Center
                navList.Padding = UDim.new(0, 6)

                pagesHost.Position = UDim2.fromOffset(0, navH)
                pagesHost.Size = UDim2.new(1, 0, 1, -navH)
            else
                local sideW = isTab and 128 or 152
                sidebar.Size = UDim2.new(0, sideW, 1, 0)
                sidebar.Position = UDim2.fromOffset(0, 0)
                sDiv.Size = UDim2.new(0, 1, 1, 0)
                sDiv.Position = UDim2.new(1, -1, 0, 0)
                creditLbl.Visible = true

                navScroll.Size = UDim2.new(1, 0, 1, -28)
                navScroll.ScrollingDirection = Enum.ScrollingDirection.Y
                navScroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
                navScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
                navScroll.ScrollBarThickness = 2
                navPad.PaddingTop = UDim.new(0, 10)
                navPad.PaddingBottom = UDim.new(0, 6)
                navPad.PaddingLeft = UDim.new(0, 8)
                navPad.PaddingRight = UDim.new(0, 8)
                navList.FillDirection = Enum.FillDirection.Vertical
                navList.VerticalAlignment = Enum.VerticalAlignment.Top
                navList.Padding = UDim.new(0, 4)

                pagesHost.Position = UDim2.fromOffset(sideW, 0)
                pagesHost.Size = UDim2.new(1, -sideW, 1, 0)
            end

            -- 4. Update tab buttons to pill style on mobile / sidebar rows on desktop
            for _, rec in ipairs(tabs) do
                if isMob then
                    rec.btn.AutomaticSize = Enum.AutomaticSize.X
                    rec.btn.Size = UDim2.fromOffset(0, 30)
                    rec.btn.Text = rec.rawName
                    rec.btn.TextXAlignment = Enum.TextXAlignment.Center
                    rec.btn.TextSize = 11
                    rec.pillPad.PaddingLeft = UDim.new(0, 11)
                    rec.pillPad.PaddingRight = UDim.new(0, 11)
                    rec.indicator.Visible = false
                else
                    rec.btn.AutomaticSize = Enum.AutomaticSize.None
                    rec.btn.Size = UDim2.new(1, 0, 0, 34)
                    rec.btn.Text = "   " .. rec.rawName
                    rec.btn.TextXAlignment = Enum.TextXAlignment.Left
                    rec.btn.TextSize = isTab and 11 or 12
                    rec.pillPad.PaddingLeft = UDim.new(0, 0)
                    rec.pillPad.PaddingRight = UDim.new(0, 0)
                end
            end
            if activeTab then selectTab(activeTab) end

            -- 5. Page padding, groups, touch heights & toast width
            local pPadX = isMob and 8 or (isTab and 11 or 14)
            local pPadY = isMob and 8 or 12
            for _, pRec in ipairs(uiState.pages) do
                pRec.pad.PaddingTop = UDim.new(0, pPadY)
                pRec.pad.PaddingBottom = UDim.new(0, isMob and 14 or 16)
                pRec.pad.PaddingLeft = UDim.new(0, pPadX)
                pRec.pad.PaddingRight = UDim.new(0, pPadX)
                pRec.list.Padding = UDim.new(0, isMob and 6 or 8)
            end
            for _, gRec in ipairs(uiState.groups) do
                reflowGroup(gRec)
            end
            for _, stRec in ipairs(uiState.statCards) do
                stRec.valLbl.TextSize = isMob and 15 or 18
                stRec.nameLbl.TextSize = isMob and 10 or 11
            end
            for _, tgRec in ipairs(uiState.toggleRows) do
                tgRec.row.Size = UDim2.new(1, 0, 0, tgRec.hasDesc and (isMob and 54 or 50) or (isMob and 42 or 38))
            end
            for _, btnRec in ipairs(uiState.buttons) do
                if not btnRec.inGroup then
                    btnRec.btn.Size = UDim2.new(1, 0, 0, isMob and 40 or 34)
                end
            end
            toastHost.Size = UDim2.fromOffset(math.min(isMob and 250 or 300, math.floor(vp.X - 24)), isMob and 180 or 260)
        end)
    end

    winObj.RefreshLayout = function(_, forceCenter)
        applyResponsiveLayout(forceCenter)
    end

    local function bindViewportSignal(cam)
        if not cam then return end
        trackConn(cam:GetPropertyChangedSignal("ViewportSize"), function()
            applyResponsiveLayout(false)
        end)
    end
    bindViewportSignal(workspace.CurrentCamera)
    trackConn(workspace:GetPropertyChangedSignal("CurrentCamera"), function()
        bindViewportSignal(workspace.CurrentCamera)
        applyResponsiveLayout(false)
    end)

    local function attachBuilderMethods(container, isRow, groupRec)
        local api = {}
        local orderCounter = 0
        local function nextOrder()
            orderCounter += 1
            return orderCounter
        end

        function api:CreateSection(sOpts)
            local wrap = Instance.new("Frame")
            wrap.LayoutOrder = nextOrder()
            wrap.Size = UDim2.new(1, 0, 0, 24)
            wrap.BackgroundTransparency = 1
            wrap.Parent = container

            local lbl = Instance.new("TextLabel")
            lbl.Size = UDim2.new(1, 0, 0, 18)
            lbl.Position = UDim2.fromOffset(0, 2)
            lbl.BackgroundTransparency = 1
            lbl.TextXAlignment = Enum.TextXAlignment.Left
            lbl.Font = Enum.Font.GothamBold
            lbl.TextSize = 11
            lbl.TextColor3 = THEME.AccentHi
            lbl.Text = string.upper(tostring(sOpts.name or ""))
            lbl.Parent = wrap

            local line = Instance.new("Frame")
            line.Size = UDim2.new(1, 0, 0, 1)
            line.Position = UDim2.new(0, 0, 1, -1)
            line.BackgroundColor3 = THEME.Border
            line.BackgroundTransparency = 0.35
            line.BorderSizePixel = 0
            line.Parent = wrap
            return lbl
        end

        function api:CreateGroup(gOpts)
            local grp = Instance.new("Frame")
            grp.LayoutOrder = nextOrder()
            grp.Size = UDim2.new(1, 0, 0, 0)
            grp.AutomaticSize = Enum.AutomaticSize.Y
            grp.BackgroundTransparency = 1
            grp.Parent = container
            local isHoriz = gOpts and gOpts.direction == "Horizontal"
            local gl = Instance.new("UIListLayout", grp)
            gl.FillDirection = isHoriz and Enum.FillDirection.Horizontal or Enum.FillDirection.Vertical
            gl.Padding = UDim.new(0, 8)
            gl.SortOrder = Enum.SortOrder.LayoutOrder
            local gRec = {
                frame = grp,
                layout = gl,
                isRow = isHoriz,
                keepRowOnMobile = (gOpts and gOpts.keepRowOnMobile == true) or false,
                items = {},
            }
            table.insert(uiState.groups, gRec)
            return attachBuilderMethods(grp, isHoriz, gRec)
        end

        function api:CreateStat(sOpts)
            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = isRow and UDim2.new(0.49, -2, 0, 56) or UDim2.new(1, 0, 0, 56)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border

            local nameLbl = Instance.new("TextLabel")
            nameLbl.Position = UDim2.fromOffset(12, 8)
            nameLbl.Size = UDim2.new(1, -24, 0, 14)
            nameLbl.BackgroundTransparency = 1
            nameLbl.TextXAlignment = Enum.TextXAlignment.Left
            nameLbl.Font = Enum.Font.GothamMedium
            nameLbl.TextSize = 11
            nameLbl.TextColor3 = THEME.Muted
            nameLbl.Text = tostring(sOpts.name or "")
            nameLbl.Parent = card

            local valLbl = Instance.new("TextLabel")
            valLbl.Position = UDim2.fromOffset(12, 24)
            valLbl.Size = UDim2.new(1, -24, 0, 24)
            valLbl.BackgroundTransparency = 1
            valLbl.TextXAlignment = Enum.TextXAlignment.Left
            valLbl.TextTruncate = Enum.TextTruncate.AtEnd
            valLbl.Font = Enum.Font.GothamBold
            valLbl.TextSize = 18
            valLbl.TextColor3 = THEME.Text
            valLbl.Text = fmtCompact(sOpts.value or 0, sOpts.prefix, sOpts.suffix)
            valLbl.Parent = card

            table.insert(uiState.statCards, { card = card, nameLbl = nameLbl, valLbl = valLbl })
            if groupRec then
                groupRec.keepRowOnMobile = true
                table.insert(groupRec.items, { frame = card, isStat = true })
                reflowGroup(groupRec)
            end

            return {
                Set = function(_, v)
                    valLbl.Text = fmtCompact(v, sOpts.prefix, sOpts.suffix)
                end,
            }
        end

        function api:CreateProgress(pOpts)
            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = UDim2.new(1, 0, 0, 48)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border

            local topLbl = Instance.new("TextLabel")
            topLbl.Position = UDim2.fromOffset(12, 7)
            topLbl.Size = UDim2.new(0.45, 0, 0, 16)
            topLbl.BackgroundTransparency = 1
            topLbl.TextXAlignment = Enum.TextXAlignment.Left
            topLbl.Font = Enum.Font.GothamBold
            topLbl.TextSize = 11
            topLbl.TextColor3 = THEME.Text
            topLbl.Text = tostring(pOpts.name or "")
            topLbl.Parent = card

            local rightLbl = Instance.new("TextLabel")
            rightLbl.Position = UDim2.new(0.42, 0, 0, 7)
            rightLbl.Size = UDim2.new(0.58, -12, 0, 16)
            rightLbl.BackgroundTransparency = 1
            rightLbl.TextXAlignment = Enum.TextXAlignment.Right
            rightLbl.TextTruncate = Enum.TextTruncate.AtEnd
            rightLbl.Font = Enum.Font.RobotoMono
            rightLbl.TextSize = 11
            rightLbl.TextColor3 = THEME.Muted
            rightLbl.Text = tostring(pOpts.text or "")
            rightLbl.Parent = card

            local track = Instance.new("Frame")
            track.Position = UDim2.fromOffset(12, 29)
            track.Size = UDim2.new(1, -24, 0, 8)
            track.BackgroundColor3 = THEME.Control
            track.BorderSizePixel = 0
            track.Parent = card
            Instance.new("UICorner", track).CornerRadius = UDim.new(1, 0)

            local fill = Instance.new("Frame")
            fill.Size = UDim2.new(0, 0, 1, 0)
            fill.BackgroundColor3 = THEME.Accent
            fill.BorderSizePixel = 0
            fill.Parent = track
            Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)

            local rMin = (pOpts.range and pOpts.range[1]) or 0
            local rMax = (pOpts.range and pOpts.range[2]) or 100
            return {
                Set = function(_, v)
                    local pct = math.clamp(((tonumber(v) or 0) - rMin) / math.max(1, rMax - rMin), 0, 1)
                    tw(fill, { Size = UDim2.new(pct, 0, 1, 0) }, 0.18)
                end,
                SetText = function(_, txt)
                    rightLbl.Text = tostring(txt or "")
                end,
            }
        end

        function api:CreateText(tOpts)
            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = UDim2.new(1, 0, 0, 0)
            card.AutomaticSize = Enum.AutomaticSize.Y
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border
            local pad = Instance.new("UIPadding", card)
            pad.PaddingTop = UDim.new(0, 8)
            pad.PaddingBottom = UDim.new(0, 8)
            pad.PaddingLeft = UDim.new(0, 12)
            pad.PaddingRight = UDim.new(0, 12)
            local cl = Instance.new("UIListLayout", card)
            cl.Padding = UDim.new(0, 3)

            local head = Instance.new("TextLabel")
            head.Size = UDim2.new(1, 0, 0, 15)
            head.BackgroundTransparency = 1
            head.TextXAlignment = Enum.TextXAlignment.Left
            head.Font = Enum.Font.GothamBold
            head.TextSize = 11
            head.TextColor3 = THEME.Text
            head.Text = tostring(tOpts.name or "")
            head.Parent = card

            local bodyLbl = Instance.new("TextLabel")
            bodyLbl.Size = UDim2.new(1, 0, 0, 0)
            bodyLbl.AutomaticSize = Enum.AutomaticSize.Y
            bodyLbl.BackgroundTransparency = 1
            bodyLbl.TextXAlignment = Enum.TextXAlignment.Left
            bodyLbl.TextWrapped = true
            bodyLbl.Font = Enum.Font.Gotham
            bodyLbl.TextSize = 11
            bodyLbl.TextColor3 = THEME.Muted
            bodyLbl.Text = tostring(tOpts.text or "")
            bodyLbl.Parent = card

            return {
                Set = function(_, txt)
                    bodyLbl.Text = tostring(txt or "")
                end,
            }
        end

        function api:CreateToggle(tOpts)
            local flag = tOpts.flag
            local val = tOpts.value == true
            if flag and savedCfg[flag] ~= nil then
                val = savedCfg[flag] == true
            end
            if flag then flagValues[flag] = val end

            local hasDesc = type(tOpts.description) == "string" and #tOpts.description > 0
            local row = Instance.new("TextButton")
            row.LayoutOrder = nextOrder()
            row.Size = UDim2.new(1, 0, 0, hasDesc and 50 or 38)
            row.BackgroundColor3 = THEME.Card
            row.Text = ""
            row.AutoButtonColor = false
            row.BorderSizePixel = 0
            row.Parent = container
            Instance.new("UICorner", row).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", row).Color = THEME.Border

            local title = Instance.new("TextLabel")
            title.Position = UDim2.fromOffset(12, hasDesc and 7 or 11)
            title.Size = UDim2.new(1, -68, 0, 16)
            title.BackgroundTransparency = 1
            title.TextXAlignment = Enum.TextXAlignment.Left
            title.TextTruncate = Enum.TextTruncate.AtEnd
            title.Font = Enum.Font.GothamMedium
            title.TextSize = 12
            title.TextColor3 = THEME.Text
            title.Text = tostring(tOpts.name or "")
            title.Parent = row

            if hasDesc then
                local desc = Instance.new("TextLabel")
                desc.Position = UDim2.fromOffset(12, 24)
                desc.Size = UDim2.new(1, -68, 0, 20)
                desc.BackgroundTransparency = 1
                desc.TextXAlignment = Enum.TextXAlignment.Left
                desc.TextTruncate = Enum.TextTruncate.AtEnd
                desc.Font = Enum.Font.Gotham
                desc.TextSize = 10
                desc.TextColor3 = THEME.Muted
                desc.Text = tOpts.description
                desc.Parent = row
            end

            local track = Instance.new("Frame")
            track.AnchorPoint = Vector2.new(1, 0.5)
            track.Position = UDim2.new(1, -12, 0.5, 0)
            track.Size = UDim2.fromOffset(38, 20)
            track.BackgroundColor3 = val and THEME.Accent or THEME.Control
            track.BorderSizePixel = 0
            track.Parent = row
            Instance.new("UICorner", track).CornerRadius = UDim.new(1, 0)

            local knob = Instance.new("Frame")
            knob.AnchorPoint = Vector2.new(0, 0.5)
            knob.Position = val and UDim2.new(1, -17, 0.5, 0) or UDim2.new(0, 3, 0.5, 0)
            knob.Size = UDim2.fromOffset(14, 14)
            knob.BackgroundColor3 = THEME.Text
            knob.BorderSizePixel = 0
            knob.Parent = track
            Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)

            local function apply(newVal, silent)
                val = newVal == true
                if flag then flagValues[flag] = val end
                tw(track, { BackgroundColor3 = val and THEME.Accent or THEME.Control }, 0.14)
                tw(knob, { Position = val and UDim2.new(1, -17, 0.5, 0) or UDim2.new(0, 3, 0.5, 0) }, 0.14)
                if not silent and tOpts.callback then
                    task.spawn(pcall, tOpts.callback, val)
                end
                if not silent and flag then saveConfig() end
            end

            row.MouseEnter:Connect(function() tw(row, { BackgroundColor3 = THEME.Control }, 0.12) end)
            row.MouseLeave:Connect(function() tw(row, { BackgroundColor3 = THEME.Card }, 0.12) end)
            row.MouseButton1Down:Connect(function() row.BackgroundColor3 = THEME.Hover end)
            row.MouseButton1Up:Connect(function() tw(row, { BackgroundColor3 = THEME.Card }, 0.12) end)
            row.MouseButton1Click:Connect(function() apply(not val, false) end)

            table.insert(uiState.toggleRows, { row = row, hasDesc = hasDesc })

            if flag and savedCfg[flag] ~= nil and tOpts.callback then
                task.defer(pcall, tOpts.callback, val)
            end
            return { Set = function(_, v) apply(v, false) end }
        end

        function api:CreateButton(bOpts)
            local btn = Instance.new("TextButton")
            btn.LayoutOrder = nextOrder()
            btn.Size = UDim2.new(1, 0, 0, uiState.mode == "mobile" and 40 or 34)
            btn.BackgroundColor3 = THEME.Control
            btn.Text = tostring(bOpts.name or "Action")
            btn.TextColor3 = THEME.Text
            btn.Font = Enum.Font.GothamMedium
            btn.TextSize = 12
            btn.TextTruncate = Enum.TextTruncate.AtEnd
            btn.AutoButtonColor = false
            btn.BorderSizePixel = 0
            btn.Parent = container
            Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 7)
            local st = Instance.new("UIStroke", btn)
            st.Color = THEME.Border
            st.Thickness = 1

            btn.MouseEnter:Connect(function()
                tw(btn, { BackgroundColor3 = THEME.Accent }, 0.12)
                tw(st, { Color = THEME.AccentHi }, 0.12)
            end)
            btn.MouseLeave:Connect(function()
                tw(btn, { BackgroundColor3 = THEME.Control }, 0.12)
                tw(st, { Color = THEME.Border }, 0.12)
            end)
            btn.MouseButton1Down:Connect(function()
                btn.BackgroundColor3 = THEME.Accent
                st.Color = THEME.AccentHi
            end)
            btn.MouseButton1Up:Connect(function()
                tw(btn, { BackgroundColor3 = THEME.Control }, 0.14)
                tw(st, { Color = THEME.Border }, 0.14)
            end)
            btn.MouseButton1Click:Connect(function()
                if bOpts.callback then task.spawn(pcall, bOpts.callback) end
            end)
            table.insert(uiState.buttons, { btn = btn, inGroup = (groupRec ~= nil) })
            if groupRec then
                table.insert(groupRec.items, { frame = btn, isStat = false })
                reflowGroup(groupRec)
            end
            return btn
        end

        function api:CreateSlider(sOpts)
            local flag = sOpts.flag
            local rMin = (sOpts.range and sOpts.range[1]) or 0
            local rMax = (sOpts.range and sOpts.range[2]) or 100
            local inc = sOpts.increment or 1
            local suffix = sOpts.suffix or ""
            local val = tonumber(sOpts.value) or rMin
            if flag and tonumber(savedCfg[flag]) then
                val = math.clamp(tonumber(savedCfg[flag]), rMin, rMax)
            end
            if flag then flagValues[flag] = val end

            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = UDim2.new(1, 0, 0, 52)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border

            local title = Instance.new("TextLabel")
            title.Position = UDim2.fromOffset(12, 7)
            title.Size = UDim2.new(0.7, 0, 0, 16)
            title.BackgroundTransparency = 1
            title.TextXAlignment = Enum.TextXAlignment.Left
            title.Font = Enum.Font.GothamMedium
            title.TextSize = 12
            title.TextColor3 = THEME.Text
            title.Text = tostring(sOpts.name or "")
            title.Parent = card

            local valLbl = Instance.new("TextLabel")
            valLbl.Position = UDim2.new(0.7, 0, 0, 7)
            valLbl.Size = UDim2.new(0.3, -12, 0, 16)
            valLbl.BackgroundTransparency = 1
            valLbl.TextXAlignment = Enum.TextXAlignment.Right
            valLbl.Font = Enum.Font.RobotoMono
            valLbl.TextSize = 11
            valLbl.TextColor3 = THEME.AccentHi
            valLbl.Text = tostring(val) .. suffix
            valLbl.Parent = card

            local track = Instance.new("TextButton")
            track.Position = UDim2.fromOffset(12, 31)
            track.Size = UDim2.new(1, -24, 0, 10)
            track.BackgroundColor3 = THEME.Control
            track.Text = ""
            track.AutoButtonColor = false
            track.BorderSizePixel = 0
            track.Parent = card
            Instance.new("UICorner", track).CornerRadius = UDim.new(1, 0)

            local fill = Instance.new("Frame")
            fill.Size = UDim2.new(math.clamp((val - rMin) / math.max(0.0001, rMax - rMin), 0, 1), 0, 1, 0)
            fill.BackgroundColor3 = THEME.Accent
            fill.BorderSizePixel = 0
            fill.Parent = track
            Instance.new("UICorner", fill).CornerRadius = UDim.new(1, 0)

            local function setVal(newVal, silent)
                local stepped = math.round((newVal - rMin) / inc) * inc + rMin
                val = math.clamp(math.floor(stepped * 100 + 0.5) / 100, rMin, rMax)
                if flag then flagValues[flag] = val end
                valLbl.Text = tostring(val) .. suffix
                local pct = math.clamp((val - rMin) / math.max(0.0001, rMax - rMin), 0, 1)
                fill.Size = UDim2.new(pct, 0, 1, 0)
                if not silent and sOpts.callback then
                    task.spawn(pcall, sOpts.callback, val)
                end
            end

            local sliding = false
            local function updateFromX(x)
                local rel = math.clamp((x - track.AbsolutePosition.X) / math.max(1, track.AbsoluteSize.X), 0, 1)
                setVal(rMin + rel * (rMax - rMin), false)
            end
            track.InputBegan:Connect(function(inp)
                if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
                    sliding = true
                    updateFromX(inp.Position.X)
                end
            end)
            trackConn(UserInputService.InputChanged, function(inp)
                if sliding and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
                    updateFromX(inp.Position.X)
                end
            end)
            trackConn(UserInputService.InputEnded, function(inp)
                if sliding and (inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch) then
                    sliding = false
                    if flag then saveConfig() end
                end
            end)

            if flag and tonumber(savedCfg[flag]) and sOpts.callback then
                task.defer(pcall, sOpts.callback, val)
            end
            return { Set = function(_, v) setVal(v, false) end }
        end

        function api:CreateDropdown(dOpts)
            local flag = dOpts.flag
            local options = dOpts.options or {}
            local cur = dOpts.value or options[1] or ""
            if flag and not dOpts.forgetState and type(savedCfg[flag]) == "string" then
                cur = savedCfg[flag]
            end
            if flag and not dOpts.forgetState then flagValues[flag] = cur end

            local wrap = Instance.new("Frame")
            wrap.LayoutOrder = nextOrder()
            wrap.Size = UDim2.new(1, 0, 0, 0)
            wrap.AutomaticSize = Enum.AutomaticSize.Y
            wrap.BackgroundColor3 = THEME.Card
            wrap.BorderSizePixel = 0
            wrap.Parent = container
            Instance.new("UICorner", wrap).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", wrap).Color = THEME.Border
            local wl = Instance.new("UIListLayout", wrap)
            wl.SortOrder = Enum.SortOrder.LayoutOrder

            local headBtn = Instance.new("TextButton")
            headBtn.LayoutOrder = 1
            headBtn.Size = UDim2.new(1, 0, 0, 38)
            headBtn.BackgroundTransparency = 1
            headBtn.Text = ""
            headBtn.AutoButtonColor = false
            headBtn.Parent = wrap

            local nameLbl = Instance.new("TextLabel")
            nameLbl.Position = UDim2.fromOffset(12, 4)
            nameLbl.Size = UDim2.new(1, -40, 0, 14)
            nameLbl.BackgroundTransparency = 1
            nameLbl.TextXAlignment = Enum.TextXAlignment.Left
            nameLbl.Font = Enum.Font.Gotham
            nameLbl.TextSize = 10
            nameLbl.TextColor3 = THEME.Muted
            nameLbl.Text = tostring(dOpts.name or "")
            nameLbl.Parent = headBtn

            local selLbl = Instance.new("TextLabel")
            selLbl.Position = UDim2.fromOffset(12, 18)
            selLbl.Size = UDim2.new(1, -40, 0, 16)
            selLbl.BackgroundTransparency = 1
            selLbl.TextXAlignment = Enum.TextXAlignment.Left
            selLbl.TextTruncate = Enum.TextTruncate.AtEnd
            selLbl.Font = Enum.Font.GothamMedium
            selLbl.TextSize = 12
            selLbl.TextColor3 = THEME.Text
            selLbl.Text = tostring(cur)
            selLbl.Parent = headBtn

            local chev = Instance.new("TextLabel")
            chev.AnchorPoint = Vector2.new(1, 0.5)
            chev.Position = UDim2.new(1, -12, 0.5, 0)
            chev.Size = UDim2.fromOffset(16, 16)
            chev.BackgroundTransparency = 1
            chev.Font = Enum.Font.GothamBold
            chev.TextSize = 11
            chev.TextColor3 = THEME.Muted
            chev.Text = "v"
            chev.Parent = headBtn

            local listFrame = Instance.new("ScrollingFrame")
            listFrame.LayoutOrder = 2
            listFrame.Visible = false
            listFrame.Size = UDim2.new(1, 0, 0, math.min(168, math.max(32, #options * 28 + 8)))
            listFrame.BackgroundColor3 = THEME.Bg
            listFrame.BorderSizePixel = 0
            listFrame.ScrollBarThickness = 3
            listFrame.ScrollBarImageColor3 = THEME.Border
            listFrame.AutomaticCanvasSize = Enum.AutomaticSize.Y
            listFrame.CanvasSize = UDim2.new(0, 0, 0, 0)
            listFrame.Parent = wrap
            local lp = Instance.new("UIPadding", listFrame)
            lp.PaddingTop = UDim.new(0, 4)
            lp.PaddingBottom = UDim.new(0, 4)
            lp.PaddingLeft = UDim.new(0, 6)
            lp.PaddingRight = UDim.new(0, 6)
            local ll = Instance.new("UIListLayout", listFrame)
            ll.Padding = UDim.new(0, 2)

            for _, opt in ipairs(options) do
                local ob = Instance.new("TextButton")
                ob.Size = UDim2.new(1, 0, 0, 26)
                ob.BackgroundColor3 = THEME.Card
                ob.Text = "  " .. tostring(opt)
                ob.TextXAlignment = Enum.TextXAlignment.Left
                ob.TextTruncate = Enum.TextTruncate.AtEnd
                ob.Font = Enum.Font.Gotham
                ob.TextSize = 11
                ob.TextColor3 = THEME.Text
                ob.AutoButtonColor = false
                ob.BorderSizePixel = 0
                ob.Parent = listFrame
                Instance.new("UICorner", ob).CornerRadius = UDim.new(0, 4)
                ob.MouseEnter:Connect(function() tw(ob, { BackgroundColor3 = THEME.Hover }, 0.1) end)
                ob.MouseLeave:Connect(function() tw(ob, { BackgroundColor3 = THEME.Card }, 0.1) end)
                ob.MouseButton1Click:Connect(function()
                    cur = opt
                    selLbl.Text = tostring(opt)
                    listFrame.Visible = false
                    chev.Text = "v"
                    if flag and not dOpts.forgetState then
                        flagValues[flag] = opt
                        saveConfig()
                    end
                    if dOpts.callback then task.spawn(pcall, dOpts.callback, opt) end
                end)
            end

            headBtn.MouseButton1Click:Connect(function()
                listFrame.Visible = not listFrame.Visible
                chev.Text = listFrame.Visible and "^" or "v"
            end)

            if flag and not dOpts.forgetState and type(savedCfg[flag]) == "string" and dOpts.callback then
                task.defer(pcall, dOpts.callback, cur)
            end
            return {
                Set = function(_, v)
                    cur = v
                    selLbl.Text = tostring(v)
                    if flag and not dOpts.forgetState then
                        flagValues[flag] = v
                        saveConfig()
                    end
                end,
            }
        end

        function api:CreateInput(iOpts)
            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = UDim2.new(1, 0, 0, 56)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border

            local lbl = Instance.new("TextLabel")
            lbl.Position = UDim2.fromOffset(12, 6)
            lbl.Size = UDim2.new(1, -24, 0, 14)
            lbl.BackgroundTransparency = 1
            lbl.TextXAlignment = Enum.TextXAlignment.Left
            lbl.Font = Enum.Font.GothamMedium
            lbl.TextSize = 11
            lbl.TextColor3 = THEME.Muted
            lbl.Text = tostring(iOpts.name or "")
            lbl.Parent = card

            local box = Instance.new("TextBox")
            box.Position = UDim2.fromOffset(12, 24)
            box.Size = UDim2.new(1, -24, 0, 24)
            box.BackgroundColor3 = THEME.Control
            box.Text = ""
            box.PlaceholderText = tostring(iOpts.placeholder or "")
            box.PlaceholderColor3 = THEME.Muted
            box.TextColor3 = THEME.Text
            box.TextXAlignment = Enum.TextXAlignment.Left
            box.Font = Enum.Font.Gotham
            box.TextSize = 11
            box.ClearTextOnFocus = false
            box.BorderSizePixel = 0
            box.Parent = card
            Instance.new("UICorner", box).CornerRadius = UDim.new(0, 5)
            local bp = Instance.new("UIPadding", box)
            bp.PaddingLeft = UDim.new(0, 8)

            box.FocusLost:Connect(function(enterPressed)
                if enterPressed and iOpts.callback then
                    task.spawn(pcall, iOpts.callback, box.Text)
                end
            end)
            return box
        end

        function api:CreateConsole(cOpts)
            local h = cOpts.height or 100
            local maxL = cOpts.maxLines or 60
            local lines = {}

            local card = Instance.new("Frame")
            card.LayoutOrder = nextOrder()
            card.Size = UDim2.new(1, 0, 0, h + 26)
            card.BackgroundColor3 = THEME.Card
            card.BorderSizePixel = 0
            card.Parent = container
            Instance.new("UICorner", card).CornerRadius = UDim.new(0, 8)
            Instance.new("UIStroke", card).Color = THEME.Border

            local head = Instance.new("TextLabel")
            head.Position = UDim2.fromOffset(12, 6)
            head.Size = UDim2.new(1, -24, 0, 14)
            head.BackgroundTransparency = 1
            head.TextXAlignment = Enum.TextXAlignment.Left
            head.Font = Enum.Font.GothamBold
            head.TextSize = 11
            head.TextColor3 = THEME.Text
            head.Text = tostring(cOpts.name or "Log")
            head.Parent = card

            local sf = Instance.new("ScrollingFrame")
            sf.Position = UDim2.fromOffset(8, 24)
            sf.Size = UDim2.new(1, -16, 0, h - 4)
            sf.BackgroundColor3 = THEME.Bg
            sf.BorderSizePixel = 0
            sf.ScrollBarThickness = 3
            sf.ScrollBarImageColor3 = THEME.Border
            sf.AutomaticCanvasSize = Enum.AutomaticSize.Y
            sf.CanvasSize = UDim2.new(0, 0, 0, 0)
            sf.Parent = card
            Instance.new("UICorner", sf).CornerRadius = UDim.new(0, 6)

            local txt = Instance.new("TextLabel")
            txt.Size = UDim2.new(1, -10, 0, 0)
            txt.Position = UDim2.fromOffset(6, 4)
            txt.AutomaticSize = Enum.AutomaticSize.Y
            txt.BackgroundTransparency = 1
            txt.TextXAlignment = Enum.TextXAlignment.Left
            txt.TextYAlignment = Enum.TextYAlignment.Top
            txt.TextWrapped = true
            txt.Font = Enum.Font.RobotoMono
            txt.TextSize = 10
            txt.TextColor3 = THEME.Muted
            txt.Text = "Belum ada log."
            txt.Parent = sf

            return {
                Append = function(_, line)
                    table.insert(lines, tostring(line))
                    if #lines > maxL then table.remove(lines, 1) end
                    txt.Text = table.concat(lines, "\n")
                    if cOpts.follow then
                        task.defer(function()
                            if sf and sf.Parent then
                                sf.CanvasPosition = Vector2.new(0, math.max(0, sf.AbsoluteCanvasSize.Y))
                            end
                        end)
                    end
                end,
                Set = function(_, raw)
                    table.clear(lines)
                    txt.Text = (raw and #raw > 0) and tostring(raw) or "Belum ada log."
                end,
            }
        end

        return api
    end

    function winObj:CreateTab(tOpts)
        local idx = #tabs + 1
        local rawName = tostring(tOpts.name or ("Tab " .. idx))
        local btn = Instance.new("TextButton")
        btn.LayoutOrder = idx
        btn.Size = UDim2.new(1, 0, 0, 34)
        btn.BackgroundColor3 = THEME.Sidebar
        btn.Text = "   " .. rawName
        btn.TextXAlignment = Enum.TextXAlignment.Left
        btn.Font = Enum.Font.GothamMedium
        btn.TextSize = 12
        btn.TextColor3 = THEME.Muted
        btn.AutoButtonColor = false
        btn.BorderSizePixel = 0
        btn.Parent = navScroll
        Instance.new("UICorner", btn).CornerRadius = UDim.new(1, 0)
        local pillPad = Instance.new("UIPadding", btn)

        local ind = Instance.new("Frame")
        ind.Position = UDim2.new(0, 0, 0.2, 0)
        ind.Size = UDim2.new(0, 3, 0.6, 0)
        ind.BackgroundColor3 = THEME.AccentHi
        ind.BorderSizePixel = 0
        ind.Visible = false
        ind.Parent = btn
        Instance.new("UICorner", ind).CornerRadius = UDim.new(1, 0)

        local page = Instance.new("ScrollingFrame")
        page.Name = "Page_" .. rawName
        page.Size = UDim2.fromScale(1, 1)
        page.BackgroundTransparency = 1
        page.BorderSizePixel = 0
        page.ScrollBarThickness = 4
        page.ScrollBarImageColor3 = THEME.Border
        page.AutomaticCanvasSize = Enum.AutomaticSize.Y
        page.CanvasSize = UDim2.new(0, 0, 0, 0)
        page.Visible = false
        page.Parent = pagesHost
        local pp = Instance.new("UIPadding", page)
        pp.PaddingTop = UDim.new(0, 12)
        pp.PaddingBottom = UDim.new(0, 16)
        pp.PaddingLeft = UDim.new(0, 14)
        pp.PaddingRight = UDim.new(0, 14)
        local pl = Instance.new("UIListLayout", page)
        pl.Padding = UDim.new(0, 8)
        pl.SortOrder = Enum.SortOrder.LayoutOrder

        local rec = { btn = btn, indicator = ind, page = page, rawName = rawName, pillPad = pillPad }
        table.insert(tabs, rec)
        table.insert(uiState.pages, { page = page, pad = pp, list = pl })

        btn.MouseEnter:Connect(function()
            if activeTab ~= rec then tw(btn, { BackgroundColor3 = THEME.Control }, 0.12) end
        end)
        btn.MouseLeave:Connect(function()
            if activeTab ~= rec then
                tw(btn, { BackgroundColor3 = (uiState.mode == "mobile") and THEME.Control or THEME.Sidebar }, 0.12)
            end
        end)
        btn.MouseButton1Click:Connect(function() selectTab(rec) end)

        if idx == 1 then selectTab(rec) end
        applyResponsiveLayout(false)
        return attachBuilderMethods(page, false, nil)
    end

    applyResponsiveLayout(true)
    return winObj
end

local window = createStudioWindow({
    name = "Warnetopia Hub",
    subtitle = "v6.0 | Responsive Mobile/PC, Aesthetic Layout & Rare Auto-Equip",
    configuration = {
        folderName = "WarnetopiaHub",
        fileName = "config_v5",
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

local function getRayfieldFrame()
    return window and window._main or nil
end

local function clampWindow(forceCenter)
    if window and window.RefreshLayout then
        pcall(function() window:RefreshLayout(forceCenter == true) end)
    end
end

-- =========================================================
-- FLOATING OPS MINI-HUD (Smoked Charcoal #1B1D22 + Warm Amber #B8864E)
-- Responsive: Desktop 620px / Tablet ~490px / Mobile ~320-410px
-- =========================================================
local lastSmartSummary = "Idle"
local opsBarGui, opsBarFrame, opsBarLayout, opsKaitunBtn, opsDot, opsCashLbl, opsRepLbl, opsGoalLbl, opsQueueLbl, opsHubBtn
local kaitunToggleRef = nil

local function applyOpsBarLayout()
    if not opsBarFrame then return end
    pcall(function()
        local cam = workspace.CurrentCamera
        local vp = cam and cam.ViewportSize or Vector2.new(1280, 720)
        if vp.X <= 0 or vp.Y <= 0 then vp = Vector2.new(1280, 720) end

        local forced = S_FLAGS.uiLayoutMode or "Auto (Responsive)"
        local isMob = (forced == "Mobile Compact") or (forced == "Auto (Responsive)" and (vp.X < 680 or vp.Y < 470))
        local isTab = (not isMob) and ((forced == "Tablet") or (forced == "Auto (Responsive)" and vp.X < 940))

        if isMob then
            local bw = math.floor(math.clamp(vp.X - 16, 260, 410))
            opsBarFrame.Size = UDim2.fromOffset(bw, 34)
            opsBarFrame.Position = UDim2.new(0.5, 0, 0, 6)
            if opsBarLayout then opsBarLayout.Padding = UDim.new(0, 6) end
            opsKaitunBtn.Size = UDim2.fromOffset(88, 24)
            opsKaitunBtn.TextSize = 10
            opsCashLbl.Size = UDim2.fromOffset(math.max(72, bw - 220), 24)
            opsCashLbl.TextSize = 11
            opsRepLbl.Visible = (bw >= 320)
            opsRepLbl.Size = UDim2.fromOffset(44, 24)
            opsRepLbl.TextSize = 11
            opsQueueLbl.Visible = false
            opsGoalLbl.Visible = false
            opsHubBtn.Size = UDim2.fromOffset(54, 24)
            opsHubBtn.TextSize = 10
        elseif isTab then
            local bw = math.floor(math.clamp(vp.X - 24, 460, 520))
            opsBarFrame.Size = UDim2.fromOffset(bw, 36)
            opsBarFrame.Position = UDim2.new(0.5, 0, 0, 10)
            if opsBarLayout then opsBarLayout.Padding = UDim.new(0, 8) end
            opsKaitunBtn.Size = UDim2.fromOffset(98, 26)
            opsKaitunBtn.TextSize = 11
            opsCashLbl.Size = UDim2.fromOffset(96, 26)
            opsCashLbl.TextSize = 12
            opsRepLbl.Visible = true
            opsRepLbl.Size = UDim2.fromOffset(50, 26)
            opsRepLbl.TextSize = 11
            opsQueueLbl.Visible = false
            opsGoalLbl.Visible = true
            opsGoalLbl.Size = UDim2.fromOffset(math.max(90, bw - 348), 26)
            opsHubBtn.Size = UDim2.fromOffset(60, 26)
            opsHubBtn.TextSize = 11
        else
            opsBarFrame.Size = UDim2.fromOffset(math.min(620, math.floor(vp.X - 24)), 38)
            opsBarFrame.Position = UDim2.new(0.5, 0, 0, 12)
            if opsBarLayout then opsBarLayout.Padding = UDim.new(0, 10) end
            opsKaitunBtn.Size = UDim2.fromOffset(106, 26)
            opsKaitunBtn.TextSize = 11
            opsCashLbl.Size = UDim2.fromOffset(108, 26)
            opsCashLbl.TextSize = 12
            opsRepLbl.Visible = true
            opsRepLbl.Size = UDim2.fromOffset(56, 26)
            opsRepLbl.TextSize = 12
            opsQueueLbl.Visible = true
            opsQueueLbl.Size = UDim2.fromOffset(58, 26)
            opsGoalLbl.Visible = true
            opsGoalLbl.Size = UDim2.fromOffset(176, 26)
            opsHubBtn.Size = UDim2.fromOffset(64, 26)
            opsHubBtn.TextSize = 11
        end
    end)
end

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
        bar.BackgroundColor3 = THEME.Header
        bar.BackgroundTransparency = 0.06
        bar.BorderSizePixel = 0
        bar.ClipsDescendants = true
        bar.Active = true
        bar.Parent = opsBarGui
        opsBarFrame = bar

        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(1, 0)
        corner.Parent = bar

        local stroke = Instance.new("UIStroke")
        stroke.Color = THEME.Border
        stroke.Transparency = 0.35
        stroke.Thickness = 1
        stroke.Parent = bar

        local pad = Instance.new("UIPadding")
        pad.PaddingLeft = UDim.new(0, 8)
        pad.PaddingRight = UDim.new(0, 8)
        pad.Parent = bar

        local layout = Instance.new("UIListLayout")
        layout.FillDirection = Enum.FillDirection.Horizontal
        layout.VerticalAlignment = Enum.VerticalAlignment.Center
        layout.Padding = UDim.new(0, 10)
        layout.SortOrder = Enum.SortOrder.LayoutOrder
        layout.Parent = bar
        opsBarLayout = layout

        -- 1. Clickable Kaitun status button (real state indicator dot + text)
        opsKaitunBtn = Instance.new("TextButton")
        opsKaitunBtn.LayoutOrder = 1
        opsKaitunBtn.Size = UDim2.fromOffset(106, 26)
        opsKaitunBtn.BackgroundColor3 = THEME.Control
        opsKaitunBtn.Text = "   KAITUN OFF"
        opsKaitunBtn.TextColor3 = THEME.Text
        opsKaitunBtn.Font = Enum.Font.GothamBold
        opsKaitunBtn.TextSize = 11
        opsKaitunBtn.AutoButtonColor = true
        opsKaitunBtn.Parent = bar
        Instance.new("UICorner", opsKaitunBtn).CornerRadius = UDim.new(1, 0)
        local kbStroke = Instance.new("UIStroke", opsKaitunBtn)
        kbStroke.Color = THEME.Border
        kbStroke.Transparency = 0.3
        kbStroke.Thickness = 1

        opsDot = Instance.new("Frame")
        opsDot.AnchorPoint = Vector2.new(0, 0.5)
        opsDot.Position = UDim2.new(0, 8, 0.5, 0)
        opsDot.Size = UDim2.fromOffset(7, 7)
        opsDot.BackgroundColor3 = THEME.Muted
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

        opsCashLbl = makeMetric(2, 108, THEME.Text)
        opsRepLbl = makeMetric(3, 56, THEME.AccentHi)
        opsQueueLbl = makeMetric(4, 58, THEME.Muted)
        opsGoalLbl = makeMetric(5, 176, THEME.Muted)

        -- Toggle main Hub visibility button (Warm Amber accent)
        opsHubBtn = Instance.new("TextButton")
        opsHubBtn.LayoutOrder = 6
        opsHubBtn.Size = UDim2.fromOffset(64, 26)
        opsHubBtn.BackgroundColor3 = THEME.Accent
        opsHubBtn.Text = "Hub"
        opsHubBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
        opsHubBtn.Font = Enum.Font.GothamBold
        opsHubBtn.TextSize = 11
        opsHubBtn.AutoButtonColor = true
        opsHubBtn.Parent = bar
        Instance.new("UICorner", opsHubBtn).CornerRadius = UDim.new(1, 0)

        opsHubBtn.MouseButton1Click:Connect(function()
            local f = getRayfieldFrame()
            if f then
                f.Visible = not f.Visible
                if f.Visible then clampWindow(false) end
            end
        end)

        applyOpsBarLayout()
        if workspace.CurrentCamera then
            trackConn(workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"), applyOpsBarLayout)
        end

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
        opsDot.BackgroundColor3 = kOn and THEME.Emerald or THEME.Muted
        opsKaitunBtn.BackgroundColor3 = kOn and Color3.fromRGB(26, 46, 38) or THEME.Control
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
        notify("Config Saved", "Tersimpan ke WarnetopiaHub/config_v5.json.")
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
local runSmartStep = nil
local lastSavedLogMsg = ""
local lastSavedLogAt = 0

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
    callback = function(v)
        S_FLAGS.smartEnabled = v
        if v and runSmartStep then
            task.spawn(runSmartStep, true)
        elseif not v then
            lastSmartSummary = "Smart OFF"
            pcall(function() smartLogText:Set("Smart Progression nonaktif. Aktifkan toggle atau Kaitun Mode.") end)
        end
    end,
})

tabSmart:CreateDropdown({
    name = "Progression Strategy",
    options = { "All-in-One Adaptive (Mix Semua)", "Balanced Profit", "Max Stars (4-5★)", "Fast Expand (Desks & Rooms)" },
    value = "All-in-One Adaptive (Mix Semua)",
    flag = "SmartMode",
    callback = function(v) S_FLAGS.smartMode = v end,
})

tabSmart:CreateToggle({
    name = "Pakai Reserve Manual (Override Auto 1.5x Tagihan)",
    description = "Jika OFF (rekomendasi), reserve otomatis hanya 1.5x tagihan harian agar uang cepat dipakai upgrade.",
    flag = "UseManualReserve",
    value = false,
    callback = function(v) S_FLAGS.useManualReserve = v end,
})

tabSmart:CreateSlider({
    name = "Manual Cash Reserve Floor (x1,000 Rp)",
    description = "Aktif jika Pakai Reserve Manual ON. Default Auto menahan 1.5x tagihan harian saja.",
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

local tidyBusy = false
local tidyCancel = false

local function runAestheticTidy(includeAllFloor)
    if tidyBusy then
        tidyCancel = true
        notify("Auto-Layout", "Menghentikan proses tata ulang...")
        return
    end
    tidyBusy = true
    tidyCancel = false
    task.spawn(function()
        local moved, skippedBusy, failed = 0, 0, 0
        local okRun, errRun = pcall(function()
            local initView = buildPlaceView()
            if not initView then return end

            -- 1. Collect all movable floor objects (desks + optionally appliances/bins/decor)
            local desks, others = {}, {}
            for uid, rec in pairs(initView.objects) do
                if not rec.p then
                    local def = Catalog.BY_ID[rec.id]
                    if def and def.place == "floor" then
                        if def.kind == "desk" then
                            if initView.busy[uid] then
                                skippedBusy += 1
                            else
                                table.insert(desks, { uid = uid, id = rec.id, rec = rec, def = def })
                            end
                        elseif includeAllFloor then
                            table.insert(others, { uid = uid, id = rec.id, rec = rec, def = def })
                        end
                    end
                end
            end

            -- Group similar desks together (console desks together, gaming desks together, basic together)
            table.sort(desks, function(a, b)
                local sa = itemScore(a.def)
                local sb = itemScore(b.def)
                if sa ~= sb then return sa > sb end
                return a.uid < b.uid
            end)
            table.sort(others, function(a, b)
                local ka = (a.def.kind == "appliance" and 1) or (a.def.kind == "bin" and 2) or 3
                local kb = (b.def.kind == "appliance" and 1) or (b.def.kind == "bin" and 2) or 3
                if ka ~= kb then return ka < kb end
                return a.uid < b.uid
            end)

            -- 2. Compute ideal target poses on a CLEAN virtual floorplan (only keeping fixed + busy items!)
            local movableSet = {}
            for _, d in ipairs(desks) do movableSet[d.uid] = true end
            for _, o in ipairs(others) do movableSet[o.uid] = true end

            local virtObjects = {}
            for uid, rec in pairs(initView.objects) do
                local rootUid = rec.p or uid
                if not movableSet[rootUid] then
                    virtObjects[uid] = rec
                end
            end
            local virtView = {
                owned = initView.owned,
                colliders = initView.colliders,
                objects = virtObjects,
                busy = initView.busy,
                surfaces = initView.surfaces,
                lotCf = initView.lotCf,
                model = initView.model,
                top = initView.top,
            }

            local plan = {}
            local sampleChair = Catalog.BY_ID.chair_plastic
            local function reserveInVirtual(entry)
                local pose = findPoseForItem(entry.id, virtView, true) or findPoseForItem(entry.id, virtView, false)
                if pose then
                    virtObjects[entry.uid] = {
                        uid = entry.uid,
                        id = entry.id,
                        x = pose.x,
                        z = pose.z,
                        r = pose.r or 0,
                        f = pose.f or 1,
                    }
                    if entry.def.kind == "desk" and sampleChair then
                        local sRes = PlaceLogic.socket(sampleChair, virtObjects[entry.uid], virtView)
                        if sRes and sRes.ok and sRes.pose then
                            virtObjects[entry.uid .. "_seat"] = {
                                uid = entry.uid .. "_seat",
                                id = sampleChair.id,
                                p = entry.uid,
                                s = "seat",
                                x = sRes.pose.x,
                                z = sRes.pose.z,
                                r = sRes.pose.r or 0,
                                f = pose.f or 1,
                            }
                        end
                    end
                    table.insert(plan, { uid = entry.uid, id = entry.id, pose = pose, kind = entry.def.kind })
                end
            end

            for _, d in ipairs(desks) do reserveInVirtual(d) end
            for _, o in ipairs(others) do reserveInVirtual(o) end

            notify("Tata Ulang Warnet", string.format("Menata %d objek ke preset '%s'...", #plan, tostring(S_FLAGS.layoutPreset)))

            -- Helper: send move and wait for real PlaceResult confirmation from server
            local placeResultRemote = Remotes:WaitForChild("PlaceResult")
            local function sendMoveAwait(uid, id, pose)
                local done, okRes = false, false
                local conn
                conn = placeResultRemote.OnClientEvent:Connect(function(res)
                    done = true
                    okRes = (type(res) == "table" and res.ok == true)
                end)
                markPlaceAttempt(id, pose)
                sendAction("move", { uid = uid, pose = pose })
                local t0 = os.clock()
                while not done and (os.clock() - t0) < 1.1 and isAlive() and not tidyCancel do
                    task.wait(0.05)
                end
                if conn then pcall(function() conn:Disconnect() end) end
                if okRes then
                    task.wait(0.12)
                else
                    -- Server rejected (e.g. 'jalur pelanggan akan tertutup'): block this pose briefly so next pick avoids it
                    blockedPoseUntil[poseKey(id, pose)] = os.clock() + 20
                end
                return okRes
            end

            -- Helper: check if pose is currently valid on live floor (passing moving = uid to PlaceLogic)
            local function canMoveNow(curView, uid, id, pose)
                local simObjects = {}
                for oUid, oRec in pairs(curView.objects) do
                    if oUid ~= uid and oRec.p ~= uid then
                        simObjects[oUid] = oRec
                    end
                end
                local simView = {
                    owned = curView.owned,
                    colliders = curView.colliders,
                    objects = simObjects,
                    busy = curView.busy,
                    surfaces = curView.surfaces,
                    lotCf = curView.lotCf,
                    model = curView.model,
                    top = curView.top,
                    moving = uid,
                }
                local ok = PlaceLogic.validate(id, { x = pose.x, z = pose.z, r = pose.r or 0, f = pose.f or 1 }, simView)
                if ok and Catalog.BY_ID[id] and Catalog.BY_ID[id].kind == "desk" and sampleChair then
                    local fakeDesk = { id = id, x = pose.x, z = pose.z, r = pose.r or 0, f = pose.f or 1, uid = "__mv__" }
                    local sOk = PlaceLogic.socket(sampleChair, fakeDesk, simView)
                    if not (sOk and sOk.ok) then ok = false end
                end
                return ok, simView
            end

            -- 3. Multi-pass execution: move unblocked items first, await server OK, fallback to next clean slot on path reject!
            local pending = {}
            -- Move non-desk clutter (decor/bins/appliances) to outer walls FIRST so walkways open up for desks
            for _, item in ipairs(plan) do
                if item.kind ~= "desk" then table.insert(pending, item) end
            end
            for _, item in ipairs(plan) do
                if item.kind == "desk" then table.insert(pending, item) end
            end

            for pass = 1, 4 do
                if tidyCancel or not isAlive() or #pending == 0 then break end
                local nextPending = {}
                local progressed = false
                for _, item in ipairs(pending) do
                    if tidyCancel or not isAlive() then break end
                    local curView = buildPlaceView()
                    if not curView then break end
                    local rec = curView.objects[item.uid]
                    if rec and not curView.busy[item.uid] then
                        local dx = (item.pose.x or 0) - (rec.x or 0)
                        local dz = (item.pose.z or 0) - (rec.z or 0)
                        local dr = math.abs((item.pose.r or 0) - (rec.r or 0))
                        if (dx * dx + dz * dz) <= 0.12 and dr <= 0.15 and (item.pose.f or 1) == (rec.f or 1) then
                            progressed = true
                        else
                            local okNow, simView = canMoveNow(curView, item.uid, item.id, item.pose)
                            local movedOk = false
                            if okNow then
                                movedOk = sendMoveAwait(item.uid, item.id, item.pose)
                                if movedOk then
                                    moved += 1
                                    progressed = true
                                end
                            end
                            if not movedOk then
                                -- Try an alternative clean aesthetic slot immediately so server path-check never stalls the item
                                local altPose = findPoseForItem(item.id, simView, true)
                                if altPose and sendMoveAwait(item.uid, item.id, altPose) then
                                    moved += 1
                                    progressed = true
                                else
                                    table.insert(nextPending, item)
                                end
                            end
                        end
                    end
                end
                pending = nextPending
                if not progressed then break end
            end
            failed = #pending
        end)
        tidyBusy = false
        if not okRun then
            notify("Tata Ulang Error", tostring(errRun))
        elseif tidyCancel then
            notify("Tata Ulang", string.format("Dihentikan. %d objek sudah dipindahkan.", moved))
        else
            local msg = string.format("Selesai! %d objek ditata rapi (%d dilewati sibuk, %d terhalang).", moved, skippedBusy, failed)
            logSmart(msg)
            notify("Tata Ulang Selesai", msg)
        end
    end)
end

tabSmart:CreateSection({ name = "Tata Ulang & Layout Estetik" })

tabSmart:CreateDropdown({
    name = "Gaya Tata Letak Warnet",
    options = { "Cybercafe Baris Lurus", "Back-to-Back Island", "Tepi Dinding Semua" },
    value = "Cybercafe Baris Lurus",
    flag = "LayoutPreset",
    callback = function(v) S_FLAGS.layoutPreset = v end,
})

local tidyRow = tabSmart:CreateGroup({ direction = "Horizontal" })
tidyRow:CreateButton({
    name = "Tata Ulang Total (Semua)",
    callback = function() runAestheticTidy(true) end,
})
tidyRow:CreateButton({
    name = "Rapikan Meja Saja",
    callback = function() runAestheticTidy(false) end,
})
tidyRow:CreateButton({
    name = "Pasang Rare di Tas",
    callback = function()
        task.spawn(function()
            local prev = S_FLAGS.smartPlaceInv
            S_FLAGS.smartPlaceInv = true
            local ran = false
            for _ = 1, 6 do
                if not isAlive() then break end
                local snap = getSnap()
                local view = buildPlaceView()
                if not snap or not view then break end
                local foundRare = false
                for id, q in pairs(snap.inventory or {}) do
                    if q > 0 and isRareItem(Catalog.BY_ID[id]) then foundRare = true break end
                end
                if not foundRare then break end
                if runSmartStep then
                    runSmartStep(true)
                    ran = true
                    task.wait(0.95)
                else
                    break
                end
            end
            S_FLAGS.smartPlaceInv = prev
            notify("Rare Auto-Equip", ran and "Selesai memasang item rare dari tas." or "Tidak ada item rare yang lebih bagus/setara di tas.")
        end)
    end,
})

tabSmart:CreateSection({ name = "Upgrade & Replacement Toggles" })

tabSmart:CreateToggle({ name = "Auto Place & Swap Better Inventory", flag = "SmartPlaceInv", value = true, callback = function(v) S_FLAGS.smartPlaceInv = v end })
tabSmart:CreateToggle({ name = "Jual Otomatis Barang Bekas Upgrade", description = "Langsung jual part lama (kursi/PC/monitor/keyboard/mouse) setelah diganti part baru (+50% cashback).", flag = "AutoSellReplaced", value = true, callback = function(v) S_FLAGS.autoSellReplaced = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Station Hardware (ROI Order)", flag = "SmartUpgrade", value = true, callback = function(v) S_FLAGS.smartUpgrade = v end })
tabSmart:CreateToggle({ name = "Prioritaskan Upgrade Kursi Semua Meja", description = "Upgrade kursi plastik ke kursi kantor/gaming lebih dulu untuk naik kenyamanan & bintang.", flag = "PrioritizeSeats", value = false, callback = function(v) S_FLAGS.prioritizeSeats = v end })
tabSmart:CreateToggle({ name = "Upgrade Kursi (Seat)", flag = "UpSeats", value = true, callback = function(v) S_FLAGS.upSeats = v end })
tabSmart:CreateToggle({ name = "Upgrade PC / Console Unit", flag = "UpUnits", value = true, callback = function(v) S_FLAGS.upUnits = v end })
tabSmart:CreateToggle({ name = "Upgrade Monitor / TV", flag = "UpDisplays", value = true, callback = function(v) S_FLAGS.upDisplays = v end })
tabSmart:CreateToggle({ name = "Upgrade Keyboard & Mouse", flag = "UpPeripherals", value = true, callback = function(v) S_FLAGS.upPeripherals = v end })
tabSmart:CreateToggle({ name = "Auto Complete Incomplete Stations", flag = "SmartComplete", value = true, callback = function(v) S_FLAGS.smartComplete = v end })
tabSmart:CreateToggle({ name = "Auto Build New Stations (Auto Perbesar)", flag = "SmartExpandDesks", value = true, callback = function(v) S_FLAGS.smartExpandDesks = v end })
tabSmart:CreateToggle({ name = "Auto Expand Rooms (Buka Ruangan)", flag = "SmartExpandRooms", value = true, callback = function(v) S_FLAGS.smartExpandRooms = v end })
tabSmart:CreateToggle({ name = "Auto Buy Appliances / AC / Bin / Arcade", flag = "SmartAppliances", value = true, callback = function(v) S_FLAGS.smartAppliances = v end })
tabSmart:CreateToggle({ name = "Auto Upgrade Internet (When Near Cap)", flag = "SmartInternet", value = true, callback = function(v) S_FLAGS.smartInternet = v end })
tabSmart:CreateToggle({ name = "Auto Buy Licenses (Matched to Tier)", flag = "SmartLicenses", value = true, callback = function(v) S_FLAGS.smartLicenses = v end })
tabSmart:CreateToggle({ name = "Auto Sell Obsolete Unused Parts", flag = "SmartSellJunk", value = false, callback = function(v) S_FLAGS.smartSellJunk = v end })

-- Smart Progression Engine v5.2 (True ROI, Comfort Tiers, Auto-Swap+Sell & Auto-Reserve)
local lastSmartAction = 0
local smartBusy = false
local smartBusySince = 0
local cachedDeskSpaceSig = ""
local cachedDeskSpaceVal = true

local function effectiveReserve(snap)
    local bills = totalDailyBills(snap)
    local autoFloor = math.max(100000, math.floor(bills * 1.5))
    if S_FLAGS.useManualReserve then
        return math.max(S_FLAGS.smartReserve, autoFloor)
    end
    return autoFloor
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
        lastSavedLogMsg = ""
        logSmart(label)
        fn()
        return true
    end

    local function saving(label, needCost)
        lastSmartAction = os.clock()
        local pct = needCost > 0 and math.clamp(math.floor((spendable / needCost) * 100), 0, 99) or 0
        lastSmartSummary = string.format("%s (%d%%)", label, pct)
        local msg = string.format(
            "Menunggu dana: %s (%d%% | %s / %s spendable | Cash %s - Reserve %s)",
            label, pct, fmtMoney(spendable), fmtMoney(needCost), fmtMoney(money), fmtMoney(reserve)
        )
        pcall(function() smartLogText:Set(msg) end)
        if label ~= lastSavedLogMsg or (os.clock() - lastSavedLogAt > 20) then
            lastSavedLogMsg = label
            lastSavedLogAt = os.clock()
            pcall(function() smartConsole:Append(os.date("%H:%M:%S ") .. msg) end)
        end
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
                            local isBetter = curItem and (
                                itemScore(invItem) > itemScore(curItem)
                                or (isRareItem(invItem) and not isRareItem(curItem) and effectiveTier(invItem) >= effectiveTier(curItem))
                            )
                            if compatible and isBetter then
                                if not bestSwap or itemScore(curItem) < itemScore(bestSwap.curItem) then
                                    bestSwap = { rec = rec, curItem = curItem }
                                end
                            end
                        end
                    end
                    if bestSwap then
                        local rec, curItem = bestSwap.rec, bestSwap.curItem
                        local oldId = curItem.id
                        local sellNote = S_FLAGS.autoSellReplaced and (" + Jual Bekas " .. curItem.name) or ""
                        return act("Swap upgrade: " .. curItem.name .. " -> " .. invItem.name .. sellNote, function()
                            lastSmartAction = os.clock() + 0.55
                            sendAction("store", { uid = rec.uid })
                            task.delay(0.4, function()
                                if isAlive() then
                                    markPlaceAttempt(itemId, { p = rec.p, s = sockName })
                                    sendAction("place", { item = itemId, pose = { p = rec.p, s = sockName } })
                                    if S_FLAGS.autoSellReplaced and curItem.price and curItem.price > 0 and not curItem.rarity and not curItem.secret and not curItem.showcase and not (Catalog.isMahakarya and Catalog.isMahakarya(oldId)) then
                                        task.delay(0.45, function()
                                            if not isAlive() then return end
                                            local sNow = getSnap()
                                            if sNow and sNow.inventory and (sNow.inventory[oldId] or 0) > 0 then
                                                sendAction("sellBag", { id = oldId, qty = 1 })
                                            end
                                        end)
                                    end
                                end
                            end)
                        end)
                    end
                end
            end
        end

        -- 1b-desk. Auto-equip rare/better desk from bag onto weaker idle desk if no free space or upgrading
        for _, entry in ipairs(sortedInv) do
            local itemId, invItem = entry.id, entry.item
            if invItem.kind == "desk" and isRareItem(invItem) then
                local bestDeskSwap = nil
                for uid, rec in pairs(view.objects) do
                    if not rec.p and not view.busy[uid] then
                        local curDef = Catalog.BY_ID[rec.id]
                        if curDef and curDef.kind == "desk" and not isRareItem(curDef) and itemScore(invItem) > itemScore(curDef) then
                            if not bestDeskSwap or itemScore(curDef) < itemScore(bestDeskSwap.curDef) then
                                bestDeskSwap = { uid = uid, rec = rec, curDef = curDef }
                            end
                        end
                    end
                end
                if bestDeskSwap then
                    local oldUid, oldRec, curDef = bestDeskSwap.uid, bestDeskSwap.rec, bestDeskSwap.curDef
                    local targetPose = { x = oldRec.x, z = oldRec.z, r = oldRec.r or 0, f = (oldRec.f and oldRec.f > 1) and oldRec.f or nil }
                    local children = {}
                    for cUid, cRec in pairs(view.objects) do
                        if cRec.p == oldUid then table.insert(children, cUid) end
                    end
                    return act("Upgrade Meja Rare: " .. curDef.name .. " -> " .. invItem.name, function()
                        lastSmartAction = os.clock() + 1.2
                        for _, cUid in ipairs(children) do
                            sendAction("store", { uid = cUid })
                        end
                        task.delay(0.35, function()
                            if not isAlive() then return end
                            sendAction("store", { uid = oldUid })
                            task.delay(0.4, function()
                                if not isAlive() then return end
                                markPlaceAttempt(itemId, targetPose)
                                sendAction("place", { item = itemId, pose = targetPose })
                            end)
                        end)
                    end)
                end
            end
        end

        -- Place floor/wall items from bag (mount AC in uncooled zones; skip home-only items until floor 3 opens)
        local uncooledForBag = getZonesMissingAc(snap, view)
        local homeOpen = GameConfig.homeTabOpen(snap.zones)
        for _, entry in ipairs(sortedInv) do
            local itemId, item = entry.id, entry.item
            if item.place ~= "stock" and item.place ~= "fixed" and item.place ~= "socket" and item.kind ~= "seat" then
                local isHomeOnly = item.needsHome or item.home or (item.kind == "decor" and item.cat == "home")
                if not isHomeOnly or homeOpen then
                    local pose = nil
                    if itemId == "ac_unit" and #uncooledForBag > 0 then
                        for _, zId in ipairs(uncooledForBag) do
                            pose = findWallPoseInZone("ac_unit", view, zId)
                            if pose then break end
                        end
                    end
                    if not pose then
                        pose = findPoseForItem(itemId, view)
                    end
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

    -- Precompute counts, active stations, average stars & weakest placed part per kind
    local placedCounts = {}
    local minPlacedScoreByKind = {}
    local deskCount = 0
    for _, rec in pairs(view.objects) do
        placedCounts[rec.id] = (placedCounts[rec.id] or 0) + 1
        local def = Catalog.BY_ID[rec.id]
        if def then
            if def.kind == "desk" then
                deskCount += 1
            elseif rec.p and def.kind then
                local sc = itemScore(def)
                if not minPlacedScoreByKind[def.kind] or sc < minPlacedScoreByKind[def.kind] then
                    minPlacedScoreByKind[def.kind] = sc
                end
            end
        end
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

    -- Only sell strictly obsolete desk parts already outclassed on every station (prevents buy-sell cash burn)
    local SELLABLE_PART_KINDS = {
        unit_pc = true, unit_console = true, display = true, keyboard = true, mouse = true, seat = true,
    }
    if S_FLAGS.smartSellJunk and snap.inventory then
        for itemId, qty in pairs(snap.inventory) do
            if qty > 0 then
                local item = Catalog.BY_ID[itemId]
                local recent = recentBuyAt[itemId] and (os.clock() - recentBuyAt[itemId] < 30)
                if item and item.price and item.price > 0 and SELLABLE_PART_KINDS[item.kind]
                    and not item.rarity and not item.secret and not item.showcase
                    and not (Catalog.isMahakarya and Catalog.isMahakarya(itemId))
                    and not recent and not missingDeskKinds[item.kind] then
                    local weakestPlaced = minPlacedScoreByKind[item.kind]
                    if weakestPlaced and itemScore(item) <= weakestPlaced then
                        return act("Sell obsolete part: " .. item.name .. " x" .. qty, function()
                            sendAction("sellBag", { id = itemId, qty = qty })
                        end)
                    end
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

        local missingAcZones = getZonesMissingAc(snap, view)
        if level >= 3 and #missingAcZones > 0 and (snap.inventory.ac_unit or 0) == 0 and not (recentBuyAt.ac_unit and os.clock() - recentBuyAt.ac_unit < 8) then
            local ac = Catalog.BY_ID.ac_unit
            local acPose = ac and isOsShopBuyable("ac_unit", ac, snap) and (findWallPoseInZone("ac_unit", view, missingAcZones[1]) or findPoseForItem("ac_unit", view))
            if acPose then
                if spendable >= ac.price then
                    return act("Buy AC 1 PK (Zona " .. tostring(missingAcZones[1]) .. ")", function()
                        markBuyAttempt("ac_unit")
                        sendAction("buy", { id = "ac_unit" })
                    end)
                else
                    return saving(ac.name .. " (Zona " .. tostring(missingAcZones[1]) .. ")", ac.price)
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

    -- 6. GOAL: Expand Rooms (cache hasDeskSpace per zone/object count so Smart Step stays instant)
    local bagHasDesk = (snap.inventory and ((snap.inventory.desk_basic or 0) + (snap.inventory.desk_gaming or 0) + (snap.inventory.desk_console or 0) > 0))
    local recentDeskBuy = recentBuyByKind.desk and (os.clock() - recentBuyByKind.desk < 6)
    local hasDeskSpace = false
    if S_FLAGS.smartExpandDesks or S_FLAGS.smartExpandRooms then
        local layoutKey = tostring(#(snap.zones or {})) .. ":" .. tostring(deskCount) .. ":" .. tostring(placedCounts.ac_unit or 0)
        if cachedDeskSpaceSig ~= layoutKey then
            cachedDeskSpaceSig = layoutKey
            cachedDeskSpaceVal = findPoseForItem("desk_basic", view) ~= nil
        end
        hasDeskSpace = S_FLAGS.smartExpandDesks and cachedDeskSpaceVal
    end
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
            local isAdaptive = (S_FLAGS.smartMode == "All-in-One Adaptive (Mix Semua)")
            local isNextFloor = (nextRoom.floor or 1) > (view.top or 1)
            -- Only expand room/floor when current space can no longer fit a new desk!
            local wantRoomNow = (not hasDeskSpace)
                or (not isNextFloor and S_FLAGS.smartMode == "Fast Expand (Desks & Rooms)" and deskCount >= 8 and spendable >= nextRoom.price)
            if wantRoomNow then
                if spendable >= nextRoom.price then
                    return act((isNextFloor and "Upgrade Lantai: " or "Expand Room: ") .. (nextRoom.buyName or nextRoom.name), function()
                        sendAction("buyRoom", { zone = nextRoom.id })
                    end)
                else
                    return saving((isNextFloor and "Lantai: " or "Room: ") .. (nextRoom.buyName or nextRoom.name), nextRoom.price)
                end
            end
        end
    end

    -- 7 & 8. 4-PHASE EARLY-TO-ENDGAME ENGINE: Focus-Fire Star Push + Reachable Tier-Jump ROI
    local isAdaptive = (S_FLAGS.smartMode == "All-in-One Adaptive (Mix Semua)")
    local function tryExpandStation(affordableOnly)
        if not (S_FLAGS.smartExpandDesks and hasDeskSpace and activePcs < curCap) then return nil end
        if bagHasDesk or recentDeskBuy then return nil end
        local desks = getUnlockedByKind("desk", level, snap)
        local chosenDesk = Catalog.BY_ID.desk_basic
        if S_FLAGS.smartMode == "Max Stars (4-5★)" or level >= 12 or (isAdaptive and spendable >= 900000) then
            for _, d in ipairs(desks) do
                if not d.consoleOnly and isOsShopBuyable(d.id, d, snap) and d.price <= math.max(spendable * 0.5, 450000) then
                    chosenDesk = d
                    break
                end
            end
        end
        if chosenDesk then
            local needTotal = chosenDesk.price + ((level >= 6) and 450000 or 245000)
            if spendable >= needTotal then
                return function()
                    return act("Expand Station: buy " .. chosenDesk.name, function()
                        markBuyAttempt(chosenDesk.id)
                        sendAction("buy", { id = chosenDesk.id })
                    end)
                end
            elseif not affordableOnly and (S_FLAGS.smartMode == "Fast Expand (Desks & Rooms)" or deskCount < 5 or (isAdaptive and #(snap.queue or {}) >= 2)) then
                return function()
                    return saving("New Station (" .. chosenDesk.name .. ")", needTotal)
                end
            end
        end
        return nil
    end

    local function tryBestUpgrade(affordableOnly)
        if not S_FLAGS.smartUpgrade then return nil end
        local kindWeight = {
            unit_pc = S_FLAGS.upUnits and 3.5 or 0,
            unit_console = S_FLAGS.upUnits and 3.5 or 0,
            display = S_FLAGS.upDisplays and 2.2 or 0,
            seat = S_FLAGS.upSeats and (S_FLAGS.prioritizeSeats and 6.0 or 2.5) or 0,
            keyboard = S_FLAGS.upPeripherals and 1.3 or 0,
            mouse = S_FLAGS.upPeripherals and 1.2 or 0,
        }
        local unlockedByKind = {}
        for k, w in pairs(kindWeight) do
            if w > 0 then
                unlockedByKind[k] = getUnlockedByKind(k, level, snap)
            else
                unlockedByKind[k] = {}
            end
        end

        -- Compute per-desk min/max effectiveTier (handles BOTH .tier AND .comfort for chairs!)
        local deskMaxTier, deskMinTier = {}, {}
        for _, rec in pairs(view.objects) do
            if rec.p then
                local c = Catalog.BY_ID[rec.id]
                if c and kindWeight[c.kind] and kindWeight[c.kind] > 0 then
                    local t = effectiveTier(c)
                    deskMaxTier[rec.p] = math.max(deskMaxTier[rec.p] or 0, t)
                    deskMinTier[rec.p] = math.min(deskMinTier[rec.p] or 99, t)
                end
            end
        end

        local isEndgame = (level >= 25 or avgStationStars >= 4.2)
        local reachableCap = isEndgame and math.huge or math.max(spendable * 1.45, income * 2.5, 650000)

        local bestGoal = nil
        local pendingBagScoreByKind = {}
        for invId, qty in pairs(snap.inventory or {}) do
            if qty > 0 then
                local it = Catalog.BY_ID[invId]
                if it and kindWeight[it.kind] and kindWeight[it.kind] > 0 then
                    local sc = itemScore(it)
                    if not pendingBagScoreByKind[it.kind] or sc > pendingBagScoreByKind[it.kind] then
                        pendingBagScoreByKind[it.kind] = sc
                    end
                end
            end
        end

        for _, rec in pairs(view.objects) do
            if rec.p and not view.busy[rec.p] then
                local cur = Catalog.BY_ID[rec.id]
                local w = cur and kindWeight[cur.kind] or 0
                local cands = cur and unlockedByKind[cur.kind]
                local hasPendingInBag = cur and pendingBagScoreByKind[cur.kind] and pendingBagScoreByKind[cur.kind] > itemScore(cur)
                local boughtRecently = cur and recentBuyByKind[cur.kind] and (os.clock() - recentBuyByKind[cur.kind] < 5)
                if w > 0 and cands and #cands > 0 and not hasPendingInBag and not boughtRecently then
                    local desk = view.objects[rec.p]
                    local mode = desk and PlaceLogic.stationMode(desk, view)
                    local chosenCand = nil
                    local cheapestHigher = nil
                    for _, cand in ipairs(cands) do
                        local compat = true
                        if mode == "pc" and cand.tvOnly then compat = false
                        elseif mode == "console" and (cand.kind == "unit_pc" or cand.kind == "keyboard" or cand.kind == "mouse") then compat = false end
                        if compat and itemScore(cand) > itemScore(cur) then
                            if not cheapestHigher or cand.price < cheapestHigher.price then
                                cheapestHigher = cand
                            end
                            if cand.price <= reachableCap then
                                chosenCand = cand
                                break
                            end
                        end
                    end
                    chosenCand = chosenCand or cheapestHigher
                    if chosenCand then
                        local curTier = math.max(1, effectiveTier(cur))
                        local tierGain = math.max(1, effectiveTier(chosenCand) - curTier)
                        local focusBonus = ((deskMaxTier[rec.p] or 1) > curTier) and 1.65 or 1.0
                        local affordBonus = (spendable >= chosenCand.price) and 1.35 or 1.0
                        local roi = ((tierGain * w * 1000000) / math.max(10000, chosenCand.price)) * focusBonus * affordBonus
                        if not bestGoal or roi > bestGoal.roi then
                            bestGoal = { rec = rec, cur = cur, cand = chosenCand, roi = roi }
                        end
                    end
                end
            end
        end

        if bestGoal then
            if spendable >= bestGoal.cand.price then
                return function()
                    return act("Focus Upgrade: " .. bestGoal.cur.name .. " -> " .. bestGoal.cand.name, function()
                        markBuyAttempt(bestGoal.cand.id)
                        sendAction("buy", { id = bestGoal.cand.id })
                    end)
                end
            elseif not affordableOnly then
                return function()
                    return saving("Upgrade: " .. bestGoal.cand.name, bestGoal.cand.price)
                end
            end
        end
        return nil
    end

    -- Phase 1..4: Strategy Router (All-in-One Adaptive dynamically blends Profit + Stars + Expand without getting stuck!)
    if isAdaptive then
        local queueLen = #(snap.queue or {})
        local needExpand = (deskCount < 5) or (queueLen >= 2 and activePcs < curCap and hasDeskSpace) or (avgStationStars >= 3.4 and activePcs < curCap and hasDeskSpace)
        local needStars = ((snap.rep or 0) < S_FLAGS.targetStars) or (avgStationStars < 3.4)

        -- First try immediate affordable actions in dynamic bottleneck order (never stall saving while another pillar is buyable!)
        if needExpand and not (needStars and avgStationStars < 2.8) then
            local exNow = tryExpandStation(true)
            if exNow then return exNow() end
            local upNow = tryBestUpgrade(true)
            if upNow then return upNow() end
        else
            local upNow = tryBestUpgrade(true)
            if upNow then return upNow() end
            local exNow = tryExpandStation(true)
            if exNow then return exNow() end
        end
        -- If nothing immediately buyable in Upgrade/Expand, fall through to Facilities & Star Decor below;
        -- store deferred saving goal if neither Facilities nor Decor buys anything.
        local deferredSave = needExpand and (tryExpandStation(false) or tryBestUpgrade(false)) or (tryBestUpgrade(false) or tryExpandStation(false))
        if deferredSave then
            -- Check affordable facilities/decor first before returning a 'saving' wait!
            if S_FLAGS.smartAppliances then
                for _, id in ipairs({ "snack_rack", "stove", "fridge", "coffee_machine", "vending", "arcade" }) do
                    local item = Catalog.BY_ID[id]
                    local recentF = recentBuyAt[id] and (os.clock() - recentBuyAt[id] < 6)
                    if item and isOsShopBuyable(id, item, snap) and (placedCounts[id] or 0) == 0 and (snap.inventory[id] or 0) == 0 and not recentF and level >= (item.level or 1) and spendable >= item.price and findPoseForItem(id, view) then
                        return act("Buy Facility: " .. item.name, function()
                            markBuyAttempt(id)
                            sendAction("buy", { id = id })
                        end)
                    end
                end
            end
            if (snap.rep or 0) < S_FLAGS.targetStars then
                local dCount = 0
                for _, rec in pairs(view.objects) do
                    local d = Catalog.BY_ID[rec.id]
                    if d and d.kind == "decor" then dCount += 1 end
                end
                if dCount < 12 then
                    for _, d in ipairs(getUnlockedByKind("decor", level, snap)) do
                        local recentD = recentBuyAt[d.id] and (os.clock() - recentBuyAt[d.id] < 6)
                        if (d.deco or 0) > 0 and d.cat ~= "home" and not d.needsHome and (snap.inventory[d.id] or 0) == 0 and not recentD and spendable >= d.price and findPoseForItem(d.id, view) then
                            return act("Adaptive Star Decor: " .. d.name, function()
                                markBuyAttempt(d.id)
                                sendAction("buy", { id = d.id })
                            end)
                        end
                    end
                end
            end
            return deferredSave()
        end
    else
        local upgradeFirst = S_FLAGS.smartMode == "Max Stars (4-5★)"
            or (S_FLAGS.smartMode ~= "Fast Expand (Desks & Rooms)" and deskCount >= 5 and (avgStationStars < 3.5 or level >= 5 or ((S_FLAGS.autoStars or S_FLAGS.kaitunMode) and (snap.rep or 0) < S_FLAGS.targetStars)))

        if upgradeFirst then
            local up = tryBestUpgrade(false)
            if up then return up() end
            local ex = tryExpandStation(false)
            if ex then return ex() end
        else
            local ex = tryExpandStation(false)
            if ex then return ex() end
            local up = tryBestUpgrade(false)
            if up then return up() end
        end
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

    -- 10. Star Decor Boost when rating < Target Stars (sort by ratio first, check pose only on top candidates)
    if (S_FLAGS.autoStars or S_FLAGS.kaitunMode or isAdaptive or S_FLAGS.smartMode == "Max Stars (4-5★)") and (snap.rep or 0) < S_FLAGS.targetStars then
        local decoCount = 0
        for _, rec in pairs(view.objects) do
            local d = Catalog.BY_ID[rec.id]
            if d and d.kind == "decor" then decoCount += 1 end
        end
        if decoCount < 12 then
            local decos = getUnlockedByKind("decor", level, snap)
            local rankedDeco = {}
            for _, d in ipairs(decos) do
                local recentD = recentBuyAt[d.id] and (os.clock() - recentBuyAt[d.id] < 6)
                if (d.deco or 0) > 0 and d.cat ~= "home" and not d.needsHome and (snap.inventory[d.id] or 0) == 0 and not recentD then
                    table.insert(rankedDeco, { item = d, ratio = (d.deco or 0) / math.max(1, d.price) })
                end
            end
            table.sort(rankedDeco, function(a, b) return a.ratio > b.ratio end)
            for idx = 1, math.min(3, #rankedDeco) do
                local d = rankedDeco[idx].item
                if findPoseForItem(d.id, view) then
                    if spendable >= d.price then
                        return act("Star Decor: " .. d.name, function()
                            markBuyAttempt(d.id)
                            sendAction("buy", { id = d.id })
                        end)
                    else
                        return saving("Star Decor: " .. d.name, d.price)
                    end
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

runSmartStep = function(force)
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

local smartActionRow = tabSmart:CreateGroup({ direction = "Horizontal" })
smartActionRow:CreateButton({
    name = "Run 1 Smart Step Now",
    callback = function()
        task.spawn(function()
            if not runSmartStep(true) then
                local sNow = getSnap()
                if sNow then
                    local res = effectiveReserve(sNow)
                    logSmart("Ditahan/Optimal. Spendable " .. fmtMoney(math.max(0, (sNow.money or 0) - res)) .. " (Reserve " .. fmtMoney(res) .. ")")
                end
            end
        end)
    end,
})
smartActionRow:CreateButton({
    name = "Reset Reserve ke Auto",
    callback = function()
        S_FLAGS.useManualReserve = false
        S_FLAGS.smartReserve = 120000
        notify("Reserve Auto", "Menggunakan auto-reserve 1.5x tagihan harian.")
        task.spawn(runSmartStep, true)
    end,
})

do
tabSmart:CreateSection({ name = "Upgrade Barang Semua Meja (+ Jual Bekas)" })
local batchKindChoice = "Kursi (Seat)"
local batchTierChoice = "Terbaik Sesuai Level"
local batchSelling = false

local batchKindMap = {
    ["Kursi (Seat)"] = { "seat" },
    ["PC Unit"] = { "unit_pc" },
    ["Monitor / TV"] = { "display" },
    ["Keyboard"] = { "keyboard" },
    ["Mouse"] = { "mouse" },
    ["Console Unit"] = { "unit_console" },
    ["Semua Bagian (Kursi+PC+Layar+KB+Mouse)"] = { "seat", "unit_pc", "display", "keyboard", "mouse" },
}

tabSmart:CreateDropdown({
    name = "Pilih Jenis Barang per Meja",
    options = {
        "Kursi (Seat)",
        "PC Unit",
        "Monitor / TV",
        "Keyboard",
        "Mouse",
        "Console Unit",
        "Semua Bagian (Kursi+PC+Layar+KB+Mouse)",
    },
    value = "Kursi (Seat)",
    forgetState = true,
    callback = function(v) batchKindChoice = v end,
})

tabSmart:CreateDropdown({
    name = "Target Level Upgrade",
    options = { "Terbaik Sesuai Level", "Tier 3 (Gaming / LED)", "Tier 2 (Kantor / Standar)" },
    value = "Terbaik Sesuai Level",
    forgetState = true,
    callback = function(v) batchTierChoice = v end,
})

local function runBatchUpgradeForDesks(kindList, tierLabel, sellOld)
    if batchSelling then
        notify("Batch Upgrade", "Proses batch upgrade masih berjalan.")
        return
    end
    batchSelling = true
    task.spawn(function()
        local okBatch, errBatch = pcall(function()
            local snap = getSnap()
            local view = buildPlaceView()
            if not snap or not view then return end
            local level = snap.level or 1
            local reserve = effectiveReserve(snap)
            local maxTierCap = (tierLabel == "Tier 2 (Kantor / Standar)" and 2.5)
                or (tierLabel == "Tier 3 (Gaming / LED)" and 3.0)
                or 99

            local targetByKind = {}
            for _, k in ipairs(kindList) do
                for _, cand in ipairs(getUnlockedByKind(k, level, snap)) do
                    if effectiveTier(cand) <= maxTierCap then
                        targetByKind[k] = cand
                        break
                    end
                end
            end

            local upgraded, skippedBusy, skippedMoney = 0, 0, 0
            local jobs = {}
            for _, rec in pairs(view.objects) do
                if rec.p then
                    local cur = Catalog.BY_ID[rec.id]
                    local cand = cur and targetByKind[cur.kind]
                    local desk = view.objects[rec.p]
                    local mode = desk and PlaceLogic.stationMode(desk, view)
                    if cur and cand and itemScore(cand) > itemScore(cur) then
                        local compat = true
                        if mode == "pc" and cand.tvOnly then compat = false
                        elseif mode == "console" and (cand.kind == "unit_pc" or cand.kind == "keyboard" or cand.kind == "mouse") then compat = false end
                        if compat then
                            if view.busy[rec.p] then
                                skippedBusy += 1
                            else
                                table.insert(jobs, { rec = rec, cur = cur, cand = cand, sock = Catalog.SOCKET_OF_KIND[cur.kind] })
                            end
                        end
                    end
                end
            end

            if #jobs == 0 then
                local msg = skippedBusy > 0
                    and (skippedBusy .. " meja sedang dipakai pelanggan, tunggu sebentar lalu klik lagi.")
                    or "Semua meja kosong sudah di target tier ini!"
                logSmart("[BATCH] " .. msg)
                notify("Batch Upgrade", msg)
                return
            end

            logSmart(string.format("[BATCH] Mulai upgrade %d part (%s)...", #jobs, batchKindChoice))
            for _, job in ipairs(jobs) do
                if not isAlive() then break end
                local sNow = getSnap()
                local avail = math.max(0, ((sNow and sNow.money) or 0) - reserve)
                if avail < job.cand.price then
                    skippedMoney += 1
                else
                    markBuyAttempt(job.cand.id)
                    sendAction("buy", { id = job.cand.id })
                    task.wait(0.45)
                    sendAction("store", { uid = job.rec.uid })
                    task.wait(0.4)
                    markPlaceAttempt(job.cand.id, { p = job.rec.p, s = job.sock })
                    sendAction("place", { item = job.cand.id, pose = { p = job.rec.p, s = job.sock } })
                    task.wait(0.5)
                    if sellOld and job.cur.price and job.cur.price > 0 and not job.cur.rarity and not job.cur.secret and not job.cur.showcase and not (Catalog.isMahakarya and Catalog.isMahakarya(job.cur.id)) then
                        local sPost = getSnap()
                        if sPost and sPost.inventory and (sPost.inventory[job.cur.id] or 0) > 0 then
                            sendAction("sellBag", { id = job.cur.id, qty = 1 })
                        end
                    end
                    upgraded += 1
                    logSmart(string.format("[BATCH %d/%d] %s -> %s%s", upgraded, #jobs, job.cur.name, job.cand.name, sellOld and " (Bekas dijual)" or ""))
                    task.wait(0.2)
                end
            end

            local summary = string.format("Selesai %d meja! (%d dipakai pelanggan, %d kurang dana)", upgraded, skippedBusy, skippedMoney)
            logSmart("[BATCH] " .. summary)
            notify("Batch Upgrade Selesai", summary)
        end)
        batchSelling = false
        if not okBatch then
            logSmart("[BATCH ERR] " .. tostring(errBatch))
        end
    end)
end

local batchBtnRow = tabSmart:CreateGroup({ direction = "Horizontal" })
batchBtnRow:CreateButton({
    name = "Upgrade Pilihan (+ Jual Bekas)",
    callback = function()
        local kList = batchKindMap[batchKindChoice] or { "seat" }
        runBatchUpgradeForDesks(kList, batchTierChoice, true)
    end,
})
batchBtnRow:CreateButton({
    name = "Upgrade Semua Kursi (+ Jual Bekas)",
    callback = function()
        runBatchUpgradeForDesks({ "seat" }, "Terbaik Sesuai Level", true)
    end,
})
end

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

-- Tab 3: WarnetOS
local osNetText, osGameText, osStaffText, osRoomText, osMenuText, osFinanceText
do
local tabOS = window:CreateTab({ name = "WarnetOS" })

tabOS:CreateSection({ name = "NetKita (Paket Internet)" })
osNetText = tabOS:CreateText({ name = "Status NetKita", text = "Memuat paket internet..." })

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
osGameText = tabOS:CreateText({ name = "Status Lisensi", text = "Memuat daftar lisensi game..." })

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
osStaffText = tabOS:CreateText({ name = "Status Karyawan", text = "Memuat data karyawan..." })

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
osRoomText = tabOS:CreateText({ name = "Ruangan Dimiliki", text = "Memuat ruangan..." })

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
osMenuText = tabOS:CreateText({ name = "Stok Kafe", text = "Memuat stok kafe..." })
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
osFinanceText = tabOS:CreateText({ name = "Laporan Keuangan Hari Ini", text = "Memuat laporan keuangan..." })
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
end

-- Tab 4: Auto Farm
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
local pricingDropdownRef = tabFarm:CreateDropdown({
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

tabTown:CreateSection({ name = "Town Stores (Remote — Tanpa Jalan)" })

local function openStoreRemote(storeId)
    local w = findWindowsRef()
    if not w or not w.openStore then
        notify("Remote Store", "Controller UI game belum siap.")
        return
    end
    local origWatch = w.watchDistance
    w.watchDistance = function() end
    local ok, err = pcall(function()
        w:openStore(storeId)
    end)
    w.watchDistance = origWatch
    if not ok then
        notify("Remote Store Error", tostring(err))
    end
end

local REMOTE_STORES = {
    ["Toko Komputer Jaya"] = "computer",
    ["Mebel Jati"] = "furniture",
    ["Minimart 24"] = "minimart",
    ["Toko Alat Kafe"] = "kitchen",
    ["Galeri Dekorasi"] = "decor",
    ["Rumah Idaman"] = "home",
}
local selectedRemoteStore = "Toko Komputer Jaya"
tabTown:CreateDropdown({
    name = "Pilih Toko Kota (Remote -10%)",
    options = { "Toko Komputer Jaya", "Mebel Jati", "Minimart 24", "Toko Alat Kafe", "Galeri Dekorasi", "Rumah Idaman" },
    value = "Toko Komputer Jaya",
    forgetState = true,
    callback = function(v) selectedRemoteStore = v end,
})

local remoteStoreRow = tabTown:CreateGroup({ direction = "Horizontal" })
remoteStoreRow:CreateButton({
    name = "Buka Toko Komputer Jaya",
    callback = function() openStoreRemote("computer") end,
})
remoteStoreRow:CreateButton({
    name = "Buka Toko Terpilih (Remote)",
    callback = function()
        local id = REMOTE_STORES[selectedRemoteStore] or "computer"
        openStoreRemote(id)
    end,
})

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

tabTown:CreateSection({ name = "Auto Warung Buffs (Remote — Tanpa Jalan)" })

local function openWarungRemote(warungId)
    local w = findWindowsRef()
    if not w or not w.openWarung then
        notify("Remote Warung", "Controller UI game belum siap.")
        return
    end
    local origWatch = w.watchDistance
    w.watchDistance = function() end
    local ok, err = pcall(function()
        w:openWarung(warungId)
    end)
    w.watchDistance = origWatch
    if not ok then
        notify("Remote Warung Error", tostring(err))
    end
end

local WARUNG_BUFF_MAP = {
    ["XP +30% (Nasi Rendang)"] = { warung = "padang", item = "nasi_rendang", buff = "smart", price = 25000 },
    ["Speed +35% (Kopi Susu)"] = { warung = "kopi", item = "kopi_susu", buff = "fast", price = 8000 },
    ["Repair +60% (Bakso Urat)"] = { warung = "bakso", item = "bakso", buff = "handy", price = 15000 },
    ["Cook +60% (Es Jeruk)"] = { warung = "esteh", item = "es_jeruk", buff = "chef", price = 7000 },
}

tabTown:CreateToggle({
    name = "Auto Eat Warung Buff (Remote)",
    description = "Otomatis makan buff pilihan langsung dari warnet saat buff habis (tanpa jalan).",
    flag = "AutoWarungBuffs",
    value = false,
    callback = function(v)
        S_FLAGS.autoWarungBuffs = v
    end,
})
tabTown:CreateDropdown({
    name = "Preferred Warung Buff",
    options = { "XP +30% (Nasi Rendang)", "Speed +35% (Kopi Susu)", "Repair +60% (Bakso Urat)", "Cook +60% (Es Jeruk)" },
    value = "XP +30% (Nasi Rendang)",
    flag = "WarungBuffChoice",
    callback = function(v) S_FLAGS.warungBuffChoice = v end,
})
local warungRow = tabTown:CreateGroup({ direction = "Horizontal" })
warungRow:CreateButton({
    name = "Makan Buff Sekarang (Remote)",
    callback = function()
        local cfg = WARUNG_BUFF_MAP[S_FLAGS.warungBuffChoice]
        if not cfg then return end
        sendAction("eat", { warung = cfg.warung, item = cfg.item })
        notify("Warung Buff (Remote)", "Makan " .. cfg.item .. " langsung dari warnet!")
    end,
})
warungRow:CreateButton({
    name = "Buka UI Warung (Remote)",
    callback = function()
        local cfg = WARUNG_BUFF_MAP[S_FLAGS.warungBuffChoice]
        openWarungRemote(cfg and cfg.warung or "padang")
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

-- Tab 6: Performa & ESP
do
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

tabPerf:CreateDropdown({
    name = "Tampilan UI (Mobile / PC)",
    options = { "Auto (Responsive)", "Mobile Compact", "Tablet", "Desktop" },
    value = "Auto (Responsive)",
    flag = "UiLayoutMode",
    callback = function(v)
        S_FLAGS.uiLayoutMode = v
        clampWindow(true)
        applyOpsBarLayout()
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

-- Physics Desync (Freeze Server Position at Base) + Operator Desk Helper
local origPhysicsBw = (type(getfflag) == "function" and pcall(getfflag, "PhysicsSenderMaxBandwidthBps")) and select(2, pcall(getfflag, "PhysicsSenderMaxBandwidthBps")) or "38760"
local desyncAnchorPart = nil
local desyncToggleRef = nil

local function getOperatorDeskPos()
    local lot = getLotModel()
    local objs = lot and lot:FindFirstChild("Objects")
    local op = objs and objs:FindFirstChild("operator_desk")
    if op then return op:GetPivot().Position end
    local lotId = getLotId()
    if lotId then
        return Layout.lotCFrame(lotId).Position + Vector3.new(3 * S, 0, 2.3 * S)
    end
    return nil
end

local function clearDesyncAnchor()
    if desyncAnchorPart and desyncAnchorPart.Parent then
        pcall(function() desyncAnchorPart:Destroy() end)
    end
    desyncAnchorPart = nil
end

local function applyDesync(enabled, walkToBaseFirst)
    S_FLAGS.desyncEnabled = enabled == true
    if enabled then
        task.spawn(function()
            if walkToBaseFirst then
                local bPos = getOperatorDeskPos()
                if bPos then
                    safeWalkTo(bPos, 5, 30, false)
                    task.wait(0.25)
                end
            end
            if not S_FLAGS.desyncEnabled or not isAlive() then return end
            if type(getfflag) == "function" then
                local ok, curBw = pcall(getfflag, "PhysicsSenderMaxBandwidthBps")
                if ok and curBw and tostring(curBw) ~= "0" then
                    origPhysicsBw = tostring(curBw)
                end
            end
            local okSet = type(setfflag) == "function" and pcall(setfflag, "PhysicsSenderMaxBandwidthBps", "0")
            clearDesyncAnchor()
            local _, hrp = getCharacterParts()
            if hrp then
                pcall(function()
                    local p = Instance.new("Part")
                    p.Name = "WHUB_DESYNC_ANCHOR"
                    p.Size = Vector3.new(2.2, 5.2, 1.4)
                    p.CFrame = hrp.CFrame
                    p.Anchored = true
                    p.CanCollide = false
                    p.CanQuery = false
                    p.CanTouch = false
                    p.Material = Enum.Material.ForceField
                    p.Color = Color3.fromRGB(20, 184, 166)
                    p.Transparency = 0.45
                    p.Parent = workspace
                    desyncAnchorPart = p
                end)
            end
            if okSet then
                notify("Desync Aktif", "Posisi server dikunci di lokasi ini. Kamu bebas jalan di client.")
            else
                notify("Desync", "Executor tidak mendukung setfflag PhysicsSenderMaxBandwidthBps.")
            end
        end)
    else
        clearDesyncAnchor()
        if type(setfflag) == "function" then
            pcall(setfflag, "PhysicsSenderMaxBandwidthBps", tostring(origPhysicsBw or "38760"))
        end
    end
end

onCleanup(function()
    clearDesyncAnchor()
    if type(setfflag) == "function" then
        pcall(setfflag, "PhysicsSenderMaxBandwidthBps", tostring(origPhysicsBw or "38760"))
    end
end)

tabPerf:CreateSection({ name = "Tween, Desync & Player" })
tabPerf:CreateDropdown({
    name = "Tween Mode (Auto-Walk / Navigasi)",
    options = { "Custom Speed (Slider)", "Turbo Burst (Anti-Rubberband)", "Safe Anti-Rubberband" },
    value = "Custom Speed (Slider)",
    flag = "TweenMode",
    callback = function(v) S_FLAGS.tweenMode = v end,
})
tabPerf:CreateSlider({
    name = "Tween Speed (Studs/Detik)",
    description = "Atur kecepatan glide/tween untuk auto-clean, repair, antar order, quest & navigasi kota.",
    range = { 12, 120 },
    increment = 2,
    value = 28,
    suffix = " st/s",
    flag = "TweenSpeed",
    callback = function(v) S_FLAGS.tweenSpeed = v end,
})
tabPerf:CreateToggle({
    name = "Auto Kembali ke Kasir Base Setelah Pergi",
    description = "Otomatis tween pulang ke meja operator setelah selesai keliling kota/kartu/hadiah.",
    flag = "AutoReturnBase",
    value = false,
    callback = function(v) S_FLAGS.autoReturnBase = v end,
})
local desyncWalkFirstOnce = false
local desyncToggle = tabPerf:CreateToggle({
    name = "Desync Posisi Server (Kelihatan di Base)",
    description = "Kunci posisi replikasi server di tempat (muncul marker teal). Pickup/beli kota butuh un-desync.",
    flag = "DesyncEnabled",
    value = false,
    callback = function(v)
        local walkFirst = desyncWalkFirstOnce
        desyncWalkFirstOnce = false
        applyDesync(v, walkFirst)
    end,
})
desyncToggleRef = desyncToggle
local desyncBtnRow = tabPerf:CreateGroup({ direction = "Horizontal" })
desyncBtnRow:CreateButton({
    name = "Desync di Kasir Base",
    callback = function()
        desyncWalkFirstOnce = true
        if desyncToggleRef and desyncToggleRef.Set then
            pcall(function() desyncToggleRef:Set(true) end)
        else
            desyncWalkFirstOnce = false
            applyDesync(true, true)
        end
    end,
})
desyncBtnRow:CreateButton({
    name = "Pulang Kasir & Un-Desync",
    callback = function()
        applyDesync(false, false)
        if desyncToggleRef and desyncToggleRef.Set then
            pcall(function() desyncToggleRef:Set(false) end)
        end
        task.spawn(function()
            local bPos = getOperatorDeskPos()
            if bPos then safeWalkTo(bPos, 5, 30, false) end
        end)
    end,
})
tabPerf:CreateSlider({
    name = "WalkSpeed",
    description = "Kecepatan jalan manual. Batas aman MOVE_GUARD ~16.3 st/s.",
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
end

-- Tab 7: Logs & Auto-Resolve Complaints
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

        -- Price too high: reset to Fair and lock strategy to Fair so loop stops raising it back
        if string.find(low, "kemahalan", 1, true) or string.find(low, "mahal", 1, true) then
            S_FLAGS.pricingMode = "Fair (100%)"
            if pricingDropdownRef and pricingDropdownRef.Set then
                pcall(function() pricingDropdownRef:Set("Fair (100%)") end)
            end
            sendAction("priceFairAll", {})
            logComplaint("  -> [FIX] Reset all prices to Fair (100%) and locked Fair pricing.")
        end

        -- Internet lag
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

        -- Hot room: check AC coverage per owned indoor zone
        if string.find(low, "panas", 1, true) then
            local viewNow = buildPlaceView()
            local missingAc = viewNow and getZonesMissingAc(snap, viewNow) or {}
            local acInBag = snap.inventory and (snap.inventory.ac_unit or 0) > 0
            local recentAc = recentBuyAt.ac_unit and (os.clock() - recentBuyAt.ac_unit < 10)
            local ac = Catalog.BY_ID.ac_unit
            if #missingAc == 0 then
                logComplaint("  -> [INFO] Semua zona indoor sudah ada AC.")
            elseif acInBag or recentAc then
                logComplaint("  -> [INFO] AC sedang dipasang di Zona " .. tostring(missingAc[1]) .. ".")
            elseif ac and (snap.level or 1) >= (ac.level or 3) and ((snap.money or 0) - effectiveReserve(snap)) >= ac.price then
                markBuyAttempt("ac_unit")
                sendAction("buy", { id = "ac_unit" })
                logComplaint("  -> [FIX] Membeli AC 1 PK untuk Zona " .. tostring(missingAc[1]) .. ".")
            else
                logComplaint("  -> [INFO] Menabung AC Zona " .. tostring(missingAc[1]) .. " (" .. fmtMoney(math.max(0, (snap.money or 0) - effectiveReserve(snap))) .. " / " .. fmtMoney(ac and ac.price or 1200000) .. " spendable).")
            end
        end

        -- Trash near desk (avoid movingLock contention with doLotMaintenance)
        if string.find(low, "sampah", 1, true) then
            if movingLock then
                logComplaint("  -> [FIX] Queued trash cleanup (worker busy).")
            else
                local lot = getLotModel()
                local objs = lot and lot:FindFirstChild("Objects")
                local cleaned = 0
                if objs then
                    for _, o in ipairs(objs:GetChildren()) do
                        local itemAttr = tostring(o:GetAttribute("Item") or "")
                        if string.sub(o.Name, 1, 6) == "trash_" or string.sub(itemAttr, 1, 6) == "trash_" then
                            local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                            if p and p.Enabled and triggerPrompt(p, true) then
                                cleaned += 1
                                task.wait(0.2)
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
    name = "Warnetopia Hub v6.0",
    text = "Dibuat oleh: Aripaja\nUI Framework: Warnetopia Studio UI (Smoked Charcoal Responsive)\nShortcut: RightShift (PC) atau tombol Hub di bar atas (Mobile/PC)\nFitur v6.0: UI Responsive HP/Tablet/PC, Quick Search, Layout Meja Estetik + Rapikan Otomatis, Auto-Equip Item Rare (Part & Meja).",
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
pcall(function()
    if setthreadidentity then pcall(setthreadidentity, 8) end
    espFolder.Parent = (gethui and gethui()) or game:GetService("CoreGui")
end)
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
    -- In Kaitun mode below target stars, keep Fair (100%) so customers never complain about high prices
    if S_FLAGS.kaitunMode and (snap.rep or 0) < S_FLAGS.targetStars and mul > 1.0 then
        mul = 1.0
    end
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
        -- Floor to 500 step so +10% never rounds up above the server's price-complaint threshold
        local target = math.clamp(math.floor((row.fair * mul) / 500) * 500, GameConfig.PRICE_MIN or 1000, GameConfig.PRICE_MAX or 150000)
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
                uid = st.uid or numToUid[st.num],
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
                local acCount = 0
                local lotM = getLotModel()
                if lotM and lotM:FindFirstChild("Objects") then
                    for _, o in ipairs(lotM.Objects:GetChildren()) do
                        if o.Name == "ac_unit" or o:GetAttribute("Item") == "ac_unit" then acCount += 1 end
                    end
                end
                local indoorZoneCount = 0
                for _, zId in ipairs(snap.zones or { "A" }) do
                    local zDef = Content.ZONE_BY_ID[zId]
                    if zDef and not zDef.outdoor then indoorZoneCount += 1 end
                end
                if (snap.level or 1) >= 3 and acCount < indoorZoneCount then
                    table.insert(issues, string.format("AC %d/%d Zona!", acCount, indoorZoneCount))
                end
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

            -- Note: DayReport is already handled by Remotes.DayReport.OnClientEvent above.
            -- Do NOT blindly close w.modal here because Bag (Tas) & WarnetOS also use w.modal!

            if (S_FLAGS.autoOpen or kOn) and not snap.open then
                local hour = math.min(1440, (LocalPlayer:GetAttribute("ClockBase") or 480) + (workspace:GetServerTimeNow() - (LocalPlayer:GetAttribute("ClockT0") or 0)) * (LocalPlayer:GetAttribute("ClockRate") or 0)) / 60
                if hour >= GameConfig.OPEN_HOUR and hour < GameConfig.CLOSE_HOUR - 1 then
                    sendAction("setOpen", { open = true })
                end
            end

            if S_FLAGS.autoHomeOpen and GameConfig.homeTabOpen(snap.zones) and not snap.homeOpen then
                sendAction("homeOpen", { open = true })
            end

            if (S_FLAGS.autoServeQueue or kOn) and snap.queue and #snap.queue > 0 then
                local now = os.clock()
                for cid, ts in pairs(recentHandledCust) do
                    if now - ts > 30 then recentHandledCust[cid] = nil end
                end
                local eligible = {}
                for _, cust in ipairs(snap.queue) do
                    if cust and cust.id and (not recentHandledCust[cust.id] or now - recentHandledCust[cust.id] > 0.9) then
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
                                sendAction("serveQueued", { id = cust.id })
                            end
                        elseif #freeDesks > 0 then
                            recentHandledCust[cust.id] = now
                            sendAction("serveQueued", { id = cust.id })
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

local function doLotMaintenance(snap)
    local kOn = S_FLAGS.kaitunMode
    local lot = getLotModel()
    if not lot then return false end
    local didWork = false
    local objs = lot:FindFirstChild("Objects")
    if objs then
        for _, o in ipairs(objs:GetChildren()) do
            if not isAlive() then break end
            local itemAttr = tostring(o:GetAttribute("Item") or "")
            if (S_FLAGS.autoClean or kOn) and (string.sub(o.Name, 1, 6) == "trash_" or string.sub(itemAttr, 1, 6) == "trash_") then
                local p = o:FindFirstChildWhichIsA("ProximityPrompt", true)
                if p and p.Enabled and triggerPrompt(p, true) then
                    didWork = true
                    task.wait(0.22)
                end
            end
            if S_FLAGS.autoRepair or kOn then
                for _, d in ipairs(o:GetDescendants()) do
                    if d:IsA("ProximityPrompt") and d.Enabled and (string.find(d.ActionText or "", "Perbaiki", 1, true) or string.find(d.ObjectText or "", "Perbaiki", 1, true)) then
                        if triggerPrompt(d, true) then
                            didWork = true
                            task.wait(0.22)
                        end
                        break
                    end
                end
            end
        end
    end

    if (S_FLAGS.autoCookDeliver or kOn) then
        if snap.holding then
            local people = lot:FindFirstChild("People")
            if people then
                for _, npc in ipairs(people:GetChildren()) do
                    for _, d in ipairs(npc:GetDescendants()) do
                        if d:IsA("ProximityPrompt") and d.Enabled and (string.find(d.ActionText or "", "Antar", 1, true) or string.find(d.ObjectText or "", "Antar", 1, true)) then
                            if triggerPrompt(d, true) then
                                didWork = true
                                task.wait(0.25)
                            end
                            break
                        end
                    end
                    if didWork then break end
                end
            end
        elseif snap.orders and #snap.orders > 0 and objs then
            local targetPrompt, isCook, prepTime = nil, false, 1.5
            -- Check ready-to-pickup dishes across all prompts first
            for _, o in ipairs(objs:GetChildren()) do
                for _, p in ipairs(o:GetDescendants()) do
                    if p:IsA("ProximityPrompt") and p.Enabled then
                        local actTxt = (p.ActionText or "") .. " " .. (p.ObjectText or "")
                        if string.find(actTxt, "Ambil", 1, true) then
                            targetPrompt = p
                            isCook = false
                            break
                        end
                    end
                end
                if targetPrompt then break end
            end
            -- Match appliance via both Item attribute and Name, scanning all child prompts
            if not targetPrompt then
                for _, ord in ipairs(snap.orders) do
                    local foodDef = ord and Content.FOODS[ord.food]
                    if foodDef then
                        for _, o in ipairs(objs:GetChildren()) do
                            local itemAttr = o:GetAttribute("Item")
                            if o.Name == foodDef.appliance or itemAttr == foodDef.appliance then
                                for _, p in ipairs(o:GetDescendants()) do
                                    if p:IsA("ProximityPrompt") and p.Enabled then
                                        local actTxt = (p.ActionText or "") .. " " .. (p.ObjectText or "")
                                        if string.find(actTxt, "Buat", 1, true)
                                            or string.find(actTxt, "Masak", 1, true)
                                            or string.find(actTxt, "Seduh", 1, true)
                                            or string.find(actTxt, foodDef.name, 1, true) then
                                            targetPrompt = p
                                            isCook = true
                                            prepTime = foodDef.prep or 1.5
                                            break
                                        end
                                    end
                                end
                            end
                            if targetPrompt then break end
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
            if not busyLot and not S_FLAGS.desyncEnabled then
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
                                    sendAction("storeBuy", { store = storeId, item = itemId })
                                    notify("Town Rare Buy (Remote)", "Bought " .. item.name .. " from " .. storeId)
                                    task.wait(0.4)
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
                        sendAction("eat", { warung = cfg.warung, item = cfg.item })
                        notify("Auto Buff (Remote)", "Makan " .. cfg.item .. " (" .. cfg.buff .. ") dari warnet!")
                        task.wait(0.4)
                    end
                end
            end

            if S_FLAGS.autoReturnBase and not S_FLAGS.desyncEnabled and not movingLock then
                local bPos = getOperatorDeskPos()
                local _, hrp = getCharacterParts()
                if bPos and hrp and (hrp.Position - bPos).Magnitude > 22 then
                    safeWalkTo(bPos, 6, 30, true)
                end
            end

            end -- closes `if not busyLot then`
        end

        task.wait(0.4)
    end
end)

notify("Warnetopia Hub v5.5", "Smart ROI, Rare Auto-Equip, Batch Upgrader, Tween & Desync siap.")
