-- =============================================================================
-- gem_trains :: Server-Authoritative OneSync Train Scheduler
-- =============================================================================
-- Because CreateMissionTrain (0x63C6CCA8E68AE8C8) always networks trains under
-- OneSync, the server owns the virtual schedule for all GoLoco consists and
-- delegates each spawn to exactly ONE client (the closest player in range),
-- preventing duplicate/overlapping trains when multiple players converge.
-- =============================================================================

local LOCO_HASH = GetHashKey('freight')
local CARRIAGE_HASHES = {
    [GetHashKey('freightcar')]   = true,
    [GetHashKey('freightcar2')]  = true,
    [GetHashKey('freightcont1')] = true,
    [GetHashKey('freightcont2')] = true,
    [GetHashKey('freightgrain')] = true,
    [GetHashKey('tankercar')]    = true,
}

local trackNodes = {}
local segLen     = {}
local cumDist    = {}
local totalLen   = 0.0
local nodeCount  = 0
local trackReady = false

local trackUploaderSrc = nil
local trackUploadAt    = 0
local uploadChunks     = {}
local expectedChunks   = 0

local trainStates = {}
for i = 1, #Config.Trains do
    trainStates[i] = {
        netId            = nil,
        entity           = 0,
        ownerSrc         = nil,
        spawning         = false,
        spawnerSrc       = nil,
        spawnRequestedAt = 0,
        pendingPos       = nil,
        virtualDist      = 0.0,
        hintIdx          = 1,
    }
end

-- -----------------------------------------------------------------------------
-- Helpers & Track Geometry
-- -----------------------------------------------------------------------------

local function wrapMod(value, period)
    if period <= 0.0 then return 0.0 end
    local m = value % period
    if m < 0.0 then m = m + period end
    return m
end

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

local function vecDist(a, b)
    local dx = a.x - b.x
    local dy = a.y - b.y
    local dz = a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function publishActiveState()
    local active = {}
    for i = 1, #Config.Trains do
        local cfg = Config.Trains[i]
        local st  = trainStates[i]
        if st.netId and st.netId > 0 then
            active[i] = {
                slot      = i,
                id        = cfg.id,
                label     = cfg.label,
                variation = cfg.variation,
                netId     = st.netId,
                speed     = cfg.speed or Config.CruiseSpeed,
            }
        end
    end
    GlobalState.gem_trains_active = active
end

local function cleanupAllTrains()
    local vehicles = GetAllVehicles()
    local engines = {}
    local carriages = {}

    for i = 1, #vehicles do
        local veh = vehicles[i]
        if veh and veh ~= 0 and DoesEntityExist(veh) then
            local mdl = GetEntityModel(veh)
            if mdl == LOCO_HASH then
                engines[#engines + 1] = veh
            elseif CARRIAGE_HASHES[mdl] then
                carriages[#carriages + 1] = veh
            end
        end
    end

    for i = 1, #engines do
        if DoesEntityExist(engines[i]) then
            DeleteEntity(engines[i])
        end
    end
    for i = 1, #carriages do
        if DoesEntityExist(carriages[i]) then
            DeleteEntity(carriages[i])
        end
    end
end

local function sampleTrack(dist)
    local d = wrapMod(dist, totalLen)
    local lo, hi = 1, nodeCount

    while lo < hi do
        local mid = math.floor((lo + hi + 1) * 0.5)
        if cumDist[mid] <= d then
            lo = mid
        else
            hi = mid - 1
        end
    end

    local nextI = (lo % nodeCount) + 1
    local a = trackNodes[lo]
    local b = trackNodes[nextI]
    local len = segLen[lo]
    local t = (len > 0.0001) and ((d - cumDist[lo]) / len) or 0.0

    local pos = vector3(
        a.x + (b.x - a.x) * t,
        a.y + (b.y - a.y) * t,
        a.z + (b.z - a.z) * t
    )

    local tangent
    if len > 0.0001 then
        tangent = vector3(
            (b.x - a.x) / len,
            (b.y - a.y) / len,
            (b.z - a.z) / len
        )
    else
        tangent = vector3(1.0, 0.0, 0.0)
    end

    return pos, tangent, lo
end

local function projectRange(pos, startOffset, endOffset, centerIdx)
    local bestDistSq = math.huge
    local bestTrackD = 0.0
    local bestIdx    = centerIdx

    for offset = startOffset, endOffset do
        local i = ((centerIdx - 1 + offset) % nodeCount) + 1
        local nextI = (i % nodeCount) + 1
        local a = trackNodes[i]
        local b = trackNodes[nextI]

        local abx = b.x - a.x
        local aby = b.y - a.y
        local abz = b.z - a.z
        local abLenSq = abx * abx + aby * aby + abz * abz

        local t = 0.0
        if abLenSq > 0.00001 then
            local apx = pos.x - a.x
            local apy = pos.y - a.y
            local apz = pos.z - a.z
            t = clamp((apx * abx + apy * aby + apz * abz) / abLenSq, 0.0, 1.0)
        end

        local cx = a.x + abx * t
        local cy = a.y + aby * t
        local cz = a.z + abz * t
        local dx = pos.x - cx
        local dy = pos.y - cy
        local dz = pos.z - cz
        local dSq = dx * dx + dy * dy + dz * dz

        if dSq < bestDistSq then
            bestDistSq = dSq
            bestTrackD = cumDist[i] + segLen[i] * t
            bestIdx = i
        end
    end

    return bestTrackD, bestIdx, math.sqrt(bestDistSq)
end

local function projectToTrack(pos, hintIdx)
    local h = hintIdx
    if h < 1 or h > nodeCount then h = 1 end

    local bestD, bestI, perp = projectRange(pos, -28, 28, h)
    if perp > 35.0 then
        bestD, bestI, perp = projectRange(pos, 0, nodeCount - 1, 1)
    end
    return bestD, bestI, perp
end

local function hasNearbyLocoOrPending(pos, existingLocos, selfSlot)
    local minSep = Config.MinSeparationDist
    for i = 1, #existingLocos do
        if vecDist(pos, existingLocos[i]) < minSep then
            return true
        end
    end
    for i = 1, #trainStates do
        if i ~= selfSlot then
            local st = trainStates[i]
            if st.spawning and st.pendingPos and vecDist(pos, st.pendingPos) < minSep then
                return true
            end
        end
    end
    return false
end

local function clearSpawnLock(state)
    state.spawning         = false
    state.spawnerSrc       = nil
    state.spawnRequestedAt = 0
    state.pendingPos       = nil
end

local function scheduleFallbackDelete(netId)
    SetTimeout(1500, function()
        if not netId or netId <= 0 then return end
        local ent = NetworkGetEntityFromNetworkId(netId)
        if ent and ent ~= 0 and DoesEntityExist(ent) then
            DeleteEntity(ent)
        end
    end)
end

-- -----------------------------------------------------------------------------
-- Network Events
-- -----------------------------------------------------------------------------

local function resetTrackUpload()
    trackUploaderSrc = nil
    trackUploadAt    = 0
    uploadChunks     = {}
    expectedChunks   = 0
end

RegisterNetEvent('gem_trains:trackBegin', function(totalChunks)
    if trackReady then return end
    local src = tonumber(source)
    if not src or src <= 0 then return end

    local now = GetGameTimer()
    if trackUploaderSrc ~= nil and trackUploaderSrc ~= src and (now - trackUploadAt) <= 15000 then
        return
    end

    local count = tonumber(totalChunks)
    if not count or count < 1 or count > 64 or math.floor(count) ~= count then
        return
    end

    trackUploaderSrc = src
    trackUploadAt    = now
    expectedChunks   = count
    uploadChunks     = {}
end)

RegisterNetEvent('gem_trains:trackChunk', function(chunkIdx, chunkStr)
    if trackReady then return end
    local src = tonumber(source)
    if not src or src ~= trackUploaderSrc then return end
    if type(chunkStr) ~= 'string' or #chunkStr > 4096 then return end

    local idx = tonumber(chunkIdx)
    if not idx or idx < 1 or idx > expectedChunks or math.floor(idx) ~= idx then
        return
    end

    uploadChunks[idx] = chunkStr
    trackUploadAt = GetGameTimer()
end)

RegisterNetEvent('gem_trains:trackEnd', function()
    if trackReady then return end
    local src = tonumber(source)
    if not src or src ~= trackUploaderSrc then return end

    local parts = {}
    for i = 1, expectedChunks do
        local c = uploadChunks[i]
        if type(c) ~= 'string' then
            resetTrackUpload()
            return
        end
        parts[i] = c
    end

    local joined = table.concat(parts, ';')
    local pts = {}
    for entry in string.gmatch(joined, '([^;]+)') do
        local xs, ys, zs = string.match(entry, '^([^,]+),([^,]+),([^,]+)$')
        local x, y, z = tonumber(xs), tonumber(ys), tonumber(zs)
        if x and y and z then
            local v = vector3(x, y, z)
            local prev = pts[#pts]
            if not prev or vecDist(prev, v) >= 0.01 then
                pts[#pts + 1] = v
            end
        end
    end

    local count = #pts
    if count < 10 then
        resetTrackUpload()
        return
    end

    local lengths = {}
    local cums = {}
    local running = 0.0
    for i = 1, count do
        local nextI = (i % count) + 1
        local len = vecDist(pts[i], pts[nextI])
        lengths[i] = len
        cums[i] = running
        running = running + len
    end

    if running < 1000.0 then
        resetTrackUpload()
        return
    end

    trackNodes = pts
    segLen     = lengths
    cumDist    = cums
    totalLen   = running
    nodeCount  = count

    for i = 1, #Config.Trains do
        local cfg = Config.Trains[i]
        trainStates[i].virtualDist = wrapMod((cfg.phase or 0.0) * totalLen, totalLen)
        local _, _, idx = sampleTrack(trainStates[i].virtualDist)
        trainStates[i].hintIdx = idx
    end

    trackReady = true
    resetTrackUpload()
    GlobalState.gem_trains_track_ready = true
end)

RegisterNetEvent('gem_trains:spawned', function(slot, netId)
    local src = tonumber(source)
    local idx = tonumber(slot)
    if not idx or not trainStates[idx] then return end

    local state = trainStates[idx]
    if not state.spawning or state.spawnerSrc ~= src then return end

    clearSpawnLock(state)

    local nId = tonumber(netId)
    if not nId or nId <= 0 then return end

    local ent = NetworkGetEntityFromNetworkId(nId)
    if not ent or ent == 0 or not DoesEntityExist(ent) then return end

    local owner = tonumber(NetworkGetEntityOwner(ent))
    state.netId    = nId
    state.entity   = ent
    state.ownerSrc = (owner and owner > 0) and owner or src

    local livePos = GetEntityCoords(ent)
    local actualD, bestIdx = projectToTrack(livePos, state.hintIdx)
    state.virtualDist = actualD
    state.hintIdx     = bestIdx

    publishActiveState()
end)

AddEventHandler('playerDropped', function()
    local src = tonumber(source)
    if src and src == trackUploaderSrc then
        resetTrackUpload()
    end
    for i = 1, #trainStates do
        local st = trainStates[i]
        if st.spawning and st.spawnerSrc == src then
            clearSpawnLock(st)
        end
    end
end)

AddEventHandler('onResourceStop', function(res)
    if res ~= GetCurrentResourceName() then return end
    cleanupAllTrains()
    GlobalState.gem_trains_active      = {}
    GlobalState.gem_trains_track_ready = false
end)

-- -----------------------------------------------------------------------------
-- Startup & 1 Hz Scheduler Loop
-- -----------------------------------------------------------------------------

CreateThread(function()
    GlobalState.gem_trains_active      = {}
    GlobalState.gem_trains_track_ready = false
    cleanupAllTrains()

    while not trackReady do
        Wait(500)
    end

    local lastTickMs = GetGameTimer()

    while true do
        local nowMs = GetGameTimer()
        local dt = (nowMs - lastTickMs) / 1000.0
        if dt < 0.0 then dt = 0.0 end
        if dt > 10.0 then dt = 10.0 end
        lastTickMs = nowMs

        local playerEntries = {}
        local rawPlayers = GetPlayers()
        for p = 1, #rawPlayers do
            local pSrc = tonumber(rawPlayers[p])
            if pSrc and pSrc > 0 then
                local ped = GetPlayerPed(rawPlayers[p])
                if ped and ped ~= 0 and DoesEntityExist(ped) then
                    playerEntries[#playerEntries + 1] = {
                        src = pSrc,
                        pos = GetEntityCoords(ped),
                    }
                end
            end
        end

        local existingLocos = {}
        local vehicles = GetAllVehicles()
        for v = 1, #vehicles do
            local veh = vehicles[v]
            if veh and veh ~= 0 and DoesEntityExist(veh) and GetEntityModel(veh) == LOCO_HASH then
                existingLocos[#existingLocos + 1] = GetEntityCoords(veh)
            end
        end

        local dirty = false

        for i = 1, #Config.Trains do
            local cfg   = Config.Trains[i]
            local state = trainStates[i]
            local speed = cfg.speed or Config.CruiseSpeed

            if state.spawning and (nowMs - state.spawnRequestedAt) > 8000 then
                clearSpawnLock(state)
            end

            if state.netId and state.netId > 0 then
                local ent = NetworkGetEntityFromNetworkId(state.netId)
                if ent and ent ~= 0 and DoesEntityExist(ent) then
                    local livePos = GetEntityCoords(ent)
                    local actualD, bestIdx = projectToTrack(livePos, state.hintIdx)
                    state.virtualDist = actualD
                    state.hintIdx     = bestIdx
                    state.entity      = ent

                    local closestDist = math.huge
                    for p = 1, #playerEntries do
                        local d = vecDist(playerEntries[p].pos, livePos)
                        if d < closestDist then closestDist = d end
                    end

                    local owner = tonumber(NetworkGetEntityOwner(ent))

                    if #playerEntries == 0 or closestDist > Config.DespawnDistance then
                        local oldNetId = state.netId
                        if owner and owner > 0 then
                            TriggerClientEvent('gem_trains:despawn', owner, oldNetId)
                        end
                        scheduleFallbackDelete(oldNetId)
                        state.netId    = nil
                        state.entity   = 0
                        state.ownerSrc = nil
                        dirty = true
                    elseif owner and owner > 0 and owner ~= state.ownerSrc then
                        state.ownerSrc = owner
                        TriggerClientEvent('gem_trains:maintain', owner, i, state.netId, speed, cfg.label)
                    end
                else
                    state.netId       = nil
                    state.entity      = 0
                    state.ownerSrc    = nil
                    state.virtualDist = wrapMod(state.virtualDist + dt * speed, totalLen)
                    dirty = true
                end
            elseif not state.spawning then
                state.virtualDist = wrapMod(state.virtualDist + dt * speed, totalLen)
                local targetPos, targetTan, targetIdx = sampleTrack(state.virtualDist)
                state.hintIdx = targetIdx

                local closestSrc  = nil
                local closestDist = math.huge
                for p = 1, #playerEntries do
                    local d = vecDist(playerEntries[p].pos, targetPos)
                    if d < closestDist then
                        closestDist = d
                        closestSrc  = playerEntries[p].src
                    end
                end

                if closestSrc and closestDist <= Config.SpawnDistance then
                    if not hasNearbyLocoOrPending(targetPos, existingLocos, i) then
                        state.spawning         = true
                        state.spawnerSrc       = closestSrc
                        state.spawnRequestedAt = nowMs
                        state.pendingPos       = targetPos

                        TriggerClientEvent(
                            'gem_trains:spawn',
                            closestSrc,
                            i,
                            cfg.variation,
                            targetPos.x, targetPos.y, targetPos.z,
                            targetTan.x, targetTan.y, targetTan.z,
                            speed,
                            cfg.label
                        )
                    end
                end
            end
        end

        if dirty then
            publishActiveState()
        end

        Wait(Config.ServerTickMs)
    end
end)
