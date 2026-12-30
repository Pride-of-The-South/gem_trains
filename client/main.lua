-- =============================================================================
-- gem_trains :: GoLoco Railroad - Controlled OneSync Train Client
-- =============================================================================
-- • NEVER spawns trains autonomously. Only spawns when instructed by the
--   server (`gem_trains:spawn`) for a single designated client.
-- • NEVER calls DeleteAllTrains() on startup so joining players never wipe
--   already-running networked trains.
-- • Reads GlobalState.gem_trains_active to apply ambient hardening, optional
--   blips, and (for the current OneSync owner only) cruise speed, headlights,
--   and crossing horns.
-- =============================================================================

local LOCO_HASH = `freight`

local resolvedDirection   = true
local directionCalibrated = false

local modelsLoaded = false
local showBlips    = Config.ShowMapBlips == true

local localTracks = {} -- slot -> { entity, blip, hardened, headlightsOn, hornCooldown }

-- -----------------------------------------------------------------------------
-- Helpers & Model Streaming
-- -----------------------------------------------------------------------------

local function vecDist(a, b)
    local dx = a.x - b.x
    local dy = a.y - b.y
    local dz = a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function ensureModelsLoaded()
    if modelsLoaded then return true end

    for i = 1, #Config.Models do
        local hash = GetHashKey(Config.Models[i])
        if IsModelInCdimage(hash) and not HasModelLoaded(hash) then
            RequestModel(hash)
            local deadline = GetGameTimer() + 5000
            while not HasModelLoaded(hash) and GetGameTimer() < deadline do
                Wait(25)
            end
        end
    end

    if not IsModelInCdimage(LOCO_HASH) or HasModelLoaded(LOCO_HASH) then
        modelsLoaded = true
        return true
    end
    return false
end

local function releaseModels()
    if not modelsLoaded then return end
    for i = 1, #Config.Models do
        local hash = GetHashKey(Config.Models[i])
        if HasModelLoaded(hash) then
            SetModelAsNoLongerNeeded(hash)
        end
    end
    modelsLoaded = false
end

local function getOrCreateTrackState(slot)
    local st = localTracks[slot]
    if not st then
        st = {
            entity       = 0,
            blip         = 0,
            hardened     = false,
            headlightsOn = nil,
            hornCooldown = {},
            label        = 'GoLoco Freight',
            speed        = Config.CruiseSpeed,
            lastDist     = -1,
        }
        localTracks[slot] = st
    end
    return st
end

local function removeSlotBlip(st)
    if st and st.blip and st.blip ~= 0 and DoesBlipExist(st.blip) then
        RemoveBlip(st.blip)
    end
    if st then st.blip = 0 end
end

local function ensureSlotBlip(st, ent, label)
    if not showBlips then
        removeSlotBlip(st)
        return
    end
    if st.blip ~= 0 and DoesBlipExist(st.blip) then return end
    if not ent or ent == 0 or not DoesEntityExist(ent) then return end

    local blip = AddBlipForEntity(ent)
    if blip and blip ~= 0 then
        SetBlipSprite(blip, 795)
        SetBlipColour(blip, 46)
        SetBlipScale(blip, 0.75)
        SetBlipAsShortRange(blip, true)
        BeginTextCommandSetBlipName('STRING')
        AddTextComponentSubstringPlayerName(label or 'GoLoco Freight')
        EndTextCommandSetBlipName(blip)
        st.blip = blip
    end
end

local function hardenEntity(ent)
    SetVehicleDoorsLocked(ent, 2)
    SetEntityInvincible(ent, true)
    SetEntityProofs(ent, true, true, true, true, true, true, true, true)
    SetEntityCanBeDamaged(ent, false)
    SetVehicleCanBreak(ent, false)
    SetVehicleExplodesOnHighExplosionDamage(ent, false)
end

local function hardenTrain(train)
    if not Config.LockAndProtect or not train or train == 0 or not DoesEntityExist(train) then return end

    hardenEntity(train)

    for c = 1, 24 do
        local car = GetTrainCarriage(train, c)
        if not car or car == 0 or not DoesEntityExist(car) then
            break
        end
        hardenEntity(car)
    end

    local drv = GetPedInVehicleSeat(train, -1)
    if drv and drv ~= 0 and DoesEntityExist(drv) then
        SetBlockingOfNonTemporaryEvents(drv, true)
        SetEntityInvincible(drv, true)
        SetPedCanBeDraggedOut(drv, false)
        SetPedFleeAttributes(drv, 0, false)
    end
end

local function updateHeadlights(st, ent)
    if not Config.EnableNightHeadlights then return end
    local hour = GetClockHours()
    local wantOn = (hour >= 19 or hour < 6)
    if st.headlightsOn == wantOn then return end

    if wantOn then
        SetVehicleLights(ent, 2)
        SetVehicleFullbeam(ent, true)
    else
        SetVehicleLights(ent, 0)
        SetVehicleFullbeam(ent, false)
    end
    st.headlightsOn = wantOn
end

local function checkCrossingHorns(st, ent, trainPos, nowMs)
    if not Config.EnableCrossingHorns then return end
    local fwd = GetEntityForwardVector(ent)
    local approachDist = Config.HornApproachDist
    local cooldown = Config.HornCooldownMs

    for i = 1, #Config.Crossings do
        local cx = Config.Crossings[i]
        if vecDist(trainPos, cx) <= approachDist then
            local lastAt = st.hornCooldown[i] or 0
            if (nowMs - lastAt) >= cooldown then
                local tx = cx.x - trainPos.x
                local ty = cx.y - trainPos.y
                if (tx * fwd.x + ty * fwd.y) > 0.0 then
                    StartVehicleHorn(ent, 1600, `HELDDOWN`, false)
                    st.hornCooldown[i] = nowMs
                    return
                end
            end
        end
    end
end

local function findNearbyExistingLoco(pos, maxDist)
    local pool = GetGamePool('CVehicle')
    for i = 1, #pool do
        local veh = pool[i]
        if veh and veh ~= 0 and DoesEntityExist(veh) and GetEntityModel(veh) == LOCO_HASH then
            if vecDist(GetEntityCoords(veh), pos) <= maxDist then
                if NetworkGetEntityIsNetworked(veh) then
                    return veh
                end
            end
        end
    end
    return 0
end

local function requestControlBrief(ent, timeoutMs)
    if NetworkHasControlOfEntity(ent) then return true end
    NetworkRequestControlOfEntity(ent)
    local deadline = GetGameTimer() + (timeoutMs or 800)
    while not NetworkHasControlOfEntity(ent) and GetGameTimer() < deadline do
        Wait(25)
    end
    return NetworkHasControlOfEntity(ent)
end

-- -----------------------------------------------------------------------------
-- Server-Driven Events
-- -----------------------------------------------------------------------------

RegisterNetEvent('gem_trains:spawn', function(slot, variation, x, y, z, tx, ty, tz, speed, label)
    if not slot or not variation or not x or not y or not z then return end

    local pos = vector3(x, y, z)
    local tan = (tx and ty and tz) and vector3(tx, ty, tz) or nil
    local cruiseSpeed = speed or Config.CruiseSpeed
    local trainLabel = label or 'GoLoco Freight'

    -- Client-side duplicate guard before creating a new networked train.
    local existing = findNearbyExistingLoco(pos, 160.0)
    if existing ~= 0 then
        local existingNetId = NetworkGetNetworkIdFromEntity(existing)
        if existingNetId and existingNetId > 0 then
            TriggerServerEvent('gem_trains:spawned', slot, existingNetId)
            return
        end
    end

    if not ensureModelsLoaded() then
        TriggerServerEvent('gem_trains:spawned', slot, 0)
        return
    end

    -- 5-arg native: always creates a networked train under OneSync.
    local train = CreateMissionTrain(variation, pos.x, pos.y, pos.z, resolvedDirection)
    if not train or train == 0 or not DoesEntityExist(train) then
        TriggerServerEvent('gem_trains:spawned', slot, 0)
        return
    end

    if not directionCalibrated and tan then
        local fwd = GetEntityForwardVector(train)
        local dot = fwd.x * tan.x + fwd.y * tan.y + fwd.z * tan.z
        if dot < -0.25 then
            DeleteMissionTrain(train)
            resolvedDirection = not resolvedDirection
            train = CreateMissionTrain(variation, pos.x, pos.y, pos.z, resolvedDirection)
            if not train or train == 0 or not DoesEntityExist(train) then
                TriggerServerEvent('gem_trains:spawned', slot, 0)
                return
            end
        end
        directionCalibrated = true
    end

    if not NetworkGetEntityIsNetworked(train) then
        NetworkRegisterEntityAsNetworked(train)
    end

    local netId = NetworkGetNetworkIdFromEntity(train)
    if netId and netId > 0 then
        SetNetworkIdCanMigrate(netId, true)
    end

    SetTrainSpeed(train, cruiseSpeed)
    SetTrainCruiseSpeed(train, cruiseSpeed)
    hardenTrain(train)

    local st = getOrCreateTrackState(slot)
    st.entity       = train
    st.hardened     = true
    st.headlightsOn = nil
    st.label        = trainLabel
    st.speed        = cruiseSpeed
    ensureSlotBlip(st, train, st.label)

    TriggerServerEvent('gem_trains:spawned', slot, netId or 0)
end)

RegisterNetEvent('gem_trains:despawn', function(netId)
    local nId = tonumber(netId)
    if not nId or nId <= 0 then return end
    if not NetworkDoesEntityExistWithNetworkId(nId) then return end

    local ent = NetworkGetEntityFromNetworkId(nId)
    if not ent or ent == 0 or not DoesEntityExist(ent) then return end

    if requestControlBrief(ent, 600) then
        DeleteMissionTrain(ent)
    end
end)

RegisterNetEvent('gem_trains:maintain', function(slot, netId, speed, label)
    local nId = tonumber(netId)
    if not nId or nId <= 0 then return end
    if not NetworkDoesEntityExistWithNetworkId(nId) then return end

    local ent = NetworkGetEntityFromNetworkId(nId)
    if not ent or ent == 0 or not DoesEntityExist(ent) then return end

    hardenTrain(ent)
    if NetworkHasControlOfEntity(ent) then
        SetTrainCruiseSpeed(ent, speed or Config.CruiseSpeed)
    end
end)

-- -----------------------------------------------------------------------------
-- Startup & Lightweight Maintenance Loop
-- -----------------------------------------------------------------------------

CreateThread(function()
    if Config.DisableVanillaTrains then
        SwitchTrainTrack(0, false)
        SwitchTrainTrack(3, false)
        SetRandomTrains(false)
        -- Never call DeleteAllTrains() here so joining players do not wipe
        -- active networked trains spawned by other players.
    end

    -- Wait briefly after session init so GlobalState finishes syncing before uploading.
    Wait(1500)

    -- First client uploads downsampled Track 0 nodes in small ASCII chunks (~1.2 KB each).
    if not GlobalState.gem_trains_track_ready then
        local count = 0
        while count < 10 and not GlobalState.gem_trains_track_ready do
            count = GetTrackNodeCount(Config.TrackIndex) or 0
            if count < 10 then Wait(500) end
        end

        if count >= 10 and not GlobalState.gem_trains_track_ready then
            local entries = {}
            local lastKept = nil
            for i = 0, count - 1 do
                local ok, coords = GetTrackNodeCoords(Config.TrackIndex, i)
                if ok and coords then
                    if not lastKept or vecDist(lastKept, coords) >= 35.0 then
                        lastKept = vector3(coords.x, coords.y, coords.z)
                        entries[#entries + 1] = ('%.1f,%.1f,%.1f'):format(coords.x, coords.y, coords.z)
                    end
                end
            end

            if #entries >= 10 then
                local chunks = {}
                local batch = {}
                for i = 1, #entries do
                    batch[#batch + 1] = entries[i]
                    if #batch >= 60 or i == #entries then
                        chunks[#chunks + 1] = table.concat(batch, ';')
                        batch = {}
                    end
                end

                if #chunks >= 1 and #chunks <= 64 and not GlobalState.gem_trains_track_ready then
                    TriggerServerEvent('gem_trains:trackBegin', #chunks)
                    Wait(50)
                    for cIdx = 1, #chunks do
                        if GlobalState.gem_trains_track_ready then break end
                        TriggerServerEvent('gem_trains:trackChunk', cIdx, chunks[cIdx])
                        Wait(50)
                    end
                    if not GlobalState.gem_trains_track_ready then
                        TriggerServerEvent('gem_trains:trackEnd')
                    end
                end
            end
        end
    end

    while true do
        local active = GlobalState.gem_trains_active
        local seenSlots = {}
        local streamedCount = 0
        local pPos = GetEntityCoords(PlayerPedId())
        local nowMs = GetGameTimer()

        if type(active) == 'table' then
            for k, info in pairs(active) do
                local slot = tonumber(info and info.slot or k)
                local netId = info and tonumber(info.netId) or 0
                if slot and netId > 0 then
                    seenSlots[slot] = true
                    local st = getOrCreateTrackState(slot)
                    st.label = info.label or 'GoLoco Freight'
                    st.speed = info.speed or Config.CruiseSpeed

                    if NetworkDoesEntityExistWithNetworkId(netId) then
                        local ent = NetworkGetEntityFromNetworkId(netId)
                        if ent and ent ~= 0 and DoesEntityExist(ent) then
                            streamedCount = streamedCount + 1

                            if st.entity ~= ent then
                                st.entity       = ent
                                st.hardened     = false
                                st.headlightsOn = nil
                                removeSlotBlip(st)
                            end

                            if not st.hardened then
                                hardenTrain(ent)
                                st.hardened = true
                            end

                            ensureSlotBlip(st, ent, st.label)

                            local trainPos = GetEntityCoords(ent)
                            st.lastDist = vecDist(pPos, trainPos)

                            if NetworkHasControlOfEntity(ent) then
                                SetTrainCruiseSpeed(ent, st.speed)
                                updateHeadlights(st, ent)
                                checkCrossingHorns(st, ent, trainPos, nowMs)
                            end
                        else
                            st.entity   = 0
                            st.hardened = false
                            st.lastDist = -1
                            removeSlotBlip(st)
                        end
                    else
                        st.entity   = 0
                        st.hardened = false
                        st.lastDist = -1
                        removeSlotBlip(st)
                    end
                end
            end
        end

        for slot, st in pairs(localTracks) do
            if not seenSlots[slot] then
                removeSlotBlip(st)
                localTracks[slot] = nil
            end
        end

        if streamedCount == 0 and modelsLoaded then
            releaseModels()
        end

        Wait(streamedCount > 0 and 400 or 1200)
    end
end)

AddEventHandler('onResourceStop', function(res)
    if res ~= GetCurrentResourceName() then return end
    for _, st in pairs(localTracks) do
        removeSlotBlip(st)
    end
    localTracks = {}
    releaseModels()
end)

-- -----------------------------------------------------------------------------
-- Exports
-- -----------------------------------------------------------------------------

exports('GetDebugState', function()
    local active = GlobalState.gem_trains_active
    local serverActive = 0
    local streamed = 0
    local nearest = math.huge
    local list = {}

    if type(active) == 'table' then
        for k, info in pairs(active) do
            serverActive = serverActive + 1
            local slot = tonumber(info and info.slot or k)
            local st = slot and localTracks[slot] or nil
            local alive = (st and st.entity ~= 0 and DoesEntityExist(st.entity)) or false
            if alive then streamed = streamed + 1 end
            if st and st.lastDist >= 0 and st.lastDist < nearest then
                nearest = st.lastDist
            end

            list[#list + 1] = {
                slot      = slot,
                id        = info.id,
                label     = info.label,
                netId     = info.netId,
                streamed  = alive,
                owner     = alive and NetworkHasControlOfEntity(st.entity) or false,
                speed     = info.speed or Config.CruiseSpeed,
                playerDist = (st and st.lastDist >= 0) and (math.floor(st.lastDist * 10.0) / 10.0) or -1,
            }
        end
    end

    return {
        ready         = GlobalState.gem_trains_track_ready == true,
        trackIndex    = Config.TrackIndex,
        serverActive  = serverActive,
        streamedCount = streamed,
        direction     = resolvedDirection,
        nearestDist   = nearest < 99990.0 and (math.floor(nearest * 10.0) / 10.0) or -1,
        showBlips     = showBlips,
        trains        = list,
    }
end)

exports('SetShowBlips', function(enabled)
    showBlips = (enabled == true)
    for _, st in pairs(localTracks) do
        if showBlips and st.entity ~= 0 and DoesEntityExist(st.entity) then
            ensureSlotBlip(st, st.entity, st.label)
        else
            removeSlotBlip(st)
        end
    end
end)
