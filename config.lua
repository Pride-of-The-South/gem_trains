Config = {}

-- Main San Andreas freight loop (trains1.dat).
Config.TrackIndex = 0

-- Disable GTA V's native random trains on freight (0) and metro (3) tracks
-- so no unsynced ghost trains collide with the scheduled GoLoco consists.
Config.DisableVanillaTrains = true

-- OneSync streaming & anti-duplicate radii (meters).
-- Server spawns a train ONLY when no duplicate locomotive is nearby and
-- delegates creation to the single closest player within SpawnDistance.
-- Trains despawn ONLY when ALL players are beyond DespawnDistance.
Config.SpawnDistance     = 360.0
Config.DespawnDistance   = 520.0
Config.MinSeparationDist = 250.0

-- Server scheduler cadence (ms). 1000 ms (1 Hz) keeps server CPU at ~0.00 ms.
Config.ServerTickMs = 1000

-- Default freight cruise speed (m/s). 18.0 m/s ~= 65 km/h.
Config.CruiseSpeed = 18.0

-- Keep ambient trains locked, invincible, and non-interactive.
Config.LockAndProtect = true

-- Enable full headlights between 19:00 and 06:00.
Config.EnableNightHeadlights = true

-- Blow locomotive horn approaching major rail-road crossings.
Config.EnableCrossingHorns = true
Config.HornApproachDist    = 80.0
Config.HornCooldownMs      = 25000

-- Ambient default is hidden blips; flip to true or use exports.gem_trains:SetShowBlips(true).
Config.ShowMapBlips = false

-- Preload all vanilla freight models on demand before CreateMissionTrain.
-- Models absent from the current game build/cdimage are safely skipped.
Config.Models = {
    'freight',
    'freightcar',
    'freightcar2',
    'freightcont1',
    'freightcont2',
    'freightgrain',
    'tankercar',
}

-- 3 evenly spaced GoLoco Railroad freight consists circling Track 0.
-- Variations 0, 7, 15 are guaranteed vanilla freight consists led by the
-- GoLoco `freight` locomotive (never metro trams).
Config.Trains = {
    {
        id        = 'goloco_101',
        label     = 'GoLoco Freight #101',
        variation = 0,
        phase     = 0.000,
        speed     = Config.CruiseSpeed,
    },
    {
        id        = 'goloco_204',
        label     = 'GoLoco Freight #204',
        variation = 7,
        phase     = 0.333,
        speed     = Config.CruiseSpeed,
    },
    {
        id        = 'goloco_309',
        label     = 'GoLoco Freight #309',
        variation = 15,
        phase     = 0.667,
        speed     = Config.CruiseSpeed,
    },
}

-- Major San Andreas freight rail-road crossings for horn bursts.
Config.Crossings = {
    vector3(-290.6,  6142.8, 31.5),  -- Paleto Bay
    vector3(-2413.2, 4195.8, 12.1),  -- Procopio / North Chumash
    vector3(1736.2,  3501.4, 37.8),  -- Sandy Shores
    vector3(2617.0,  2919.6, 39.2),  -- Senora / Route 68
    vector3(1322.5,  -716.0, 68.1),  -- East Vinewood / Mirror Park
    vector3(698.3,  -1273.5, 25.1),  -- La Mesa / Popular St
    vector3(674.8,  -2055.2, 29.2),  -- Cypress Flats / El Rancho
    vector3(198.2,  -1778.4, 29.0),  -- Davis / Carson Ave
}
