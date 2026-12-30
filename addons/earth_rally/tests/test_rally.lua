local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path
local T = { passed = 0, failed = 0 }
function T.check(ok, label)
  if ok then T.passed = T.passed + 1 else T.failed = T.failed + 1; print('FAIL: ' .. label) end
end
local geometry = require('earthRally/stages')
local sample = { stages = { {
  name = 'Test', start = { lat = 0, lon = 0 },
  checkpoints = { { lat = .0005, lon = 0, radius = 20 }, { lat = .001, lon = 0, radius = 20 } }
} } }
T.check(geometry.validate(sample) ~= nil, 'valid stage accepted')
T.check(geometry.validate({ stages = {} }) == nil, 'empty stage list rejected')
T.check(geometry.validate({ stages = { { name = 'Bad', start = { lat = 91, lon = 0 },
  checkpoints = { { lat = 0, lon = 0 } } } } }) == nil, 'bad coordinates rejected')
T.check(geometry.validate({ stages = { { name = 'Bad', start = { lat = 0, lon = 0 },
  checkpoints = { { lat = 0, lon = 0, radius = 0 } } } } }) == nil, 'bad radius rejected')
local many = {}
for i = 1, 12 do many[i] = { lat = 0, lon = i } end
T.check(geometry.validate({ stages = { { name = 'Bad', start = { lat = 0, lon = 0 },
  checkpoints = many } } }) == nil, 'too many checkpoints rejected')
local hit = geometry.entry({ lat = -.001, lon = 0 }, { lat = .001, lon = 0 }, { lat = 0, lon = 0, radius = 20 })
T.check(hit and hit > .4 and hit < .5, 'fast segment enters circle')
T.check(not geometry.entry({ lat = -.001, lon = .001 }, { lat = .001, lon = .001 },
  { lat = 0, lon = 0, radius = 20 }), 'segment missing circle ignored')
T.check(geometry.distance({ lat = 0, lon = 179.9999 }, { lat = 0, lon = -179.9999 }) < 25,
  'distance handles antimeridian')

local pos = { lat = 0, lon = 0, speed = 0, camera = false }
local connected, ready, rebasing, routeVersion = true, true, false, 0
local destination, waypoints, actions = nil, {}, {}
local car = { getID = function() return 7 end }
local releaseFails = false
local markerLines, markerFirst = 0, nil
function vec3(x, y, z) return { x = x, y = y, z = z } end
function ColorF(r, g, b, a) return { r, g, b, a } end
debugDrawer = { drawLineInstance = function(_, a)
  markerLines = markerLines + 1
  if not markerFirst then markerFirst = a end
end }
function getPlayerVehicle() return car end
function getObjectByID(id) if id == 7 then return car end end
local savedScores
FS = { fileExists = function(_, path) return path == '/settings/earthRally-scores.json' and savedScores ~= nil end }
function jsonReadFile(path) if path == '/settings/earthRally-scores.json' then return savedScores end return sample end
function jsonWriteFile(_, data) savedScores = data; return true end
core_vehicleBridge = { executeAction = function(_, action, value)
  actions[#actions + 1] = { action, value }
  if value == false and releaseFails then return false end
end }
beamngEarth_api = {
  version = function() return 1, 13 end,
  has = function() return true end,
  ready = function() return ready end,
  inWorld = function() return true end,
  connected = function() return connected end,
  rebasing = function() return rebasing end,
  pose = function() return { lat = pos.lat, lon = pos.lon, speed = pos.speed, camera = pos.camera,
    alt = 0, anchorLat = 0, anchorLon = 0 } end,
  toGame = function() return 0, 0, 0 end,
  groundHeight = function() return 0 end,
  teleport = function() return true end,
  gpsSetRoute = function(points)
    destination, waypoints = points[#points], {}
    for i = 1, #points - 1 do waypoints[i] = points[i] end
    return true
  end,
  gps = function() return destination and { lat = destination.lat, lon = destination.lon,
    routeVersion = routeVersion, waypoints = waypoints } end,
}
local rally = require('earthRally/main')
rally.onExtensionLoaded()
T.check(rally.status().state == 'idle' and #rally.status().stages == 1, 'loads stages')
T.check(rally.teleport() and rally.status().state == 'teleporting', 'starts teleport')
rally.onUpdate(1, 1)
T.check(rally.status().state == 'teleporting', 'waits for teleport event')
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.status().state == 'ready' and destination.lat == .001, 'submits route after teleport')
rally.onUpdate(0, 0)
T.check(markerLines == 0, 'does not draw red start ring when stage is ready')
T.check(not rally.start(), 'cannot start before route planning')
routeVersion = 1
local savedWaypoint = waypoints[1]
waypoints = {}
T.check(not rally.start(), 'cannot start after route waypoints change')
waypoints = { savedWaypoint }
pos.lat = 61 / 111195
T.check(not rally.start(), 'cannot start outside the 60 m start radius')
pos.lat = 59 / 111195
T.check(rally.start() and actions[#actions][2] == true, 'can start within 60 m even outside the marker')
pos.lat = 0
rally.onUpdate(3, 0)
T.check(rally.status().countdown == 3, 'countdown pauses with simulation')
rally.onUpdate(3, 3)
T.check(rally.status().state == 'running' and actions[#actions][2] == false, 'go releases car')
local previousLines = markerLines
rally.onUpdate(0, 0)
T.check(markerLines == previousLines, 'hides start ring while running')
pos.lat, pos.speed = .0007, 100
rally.onUpdate(1, 1)
T.check(rally.status().nextCheckpoint == 2, 'crosses first checkpoint')
rally.onUpdate(2, 0)
T.check(rally.status().elapsed == 1, 'timer pauses with simulation')
pos.lat = .0012
rally.onUpdate(1, 1)
T.check(rally.status().state == 'finished' and rally.status().elapsed > 1 and rally.status().elapsed < 2,
  'finish crossing interpolates time')
local firstBest = rally.status().bestTime
T.check(firstBest == rally.status().elapsed and savedScores ~= nil, 'first completed run saves personal best')

pos.lat, pos.speed = 0, 0
T.check(rally.start(), 'can start a comparison run')
rally.onUpdate(3, 3)
pos.lat, pos.speed = .0007, 100
rally.onUpdate(2, 2)
T.check(rally.status().splitIndex == 1 and rally.status().splitDelta > 0, 'slower checkpoint shows positive split')
pos.lat = .0012
rally.onUpdate(2, 2)
T.check(rally.status().state == 'finished' and rally.status().bestTime == firstBest
  and rally.status().splitIndex == 2 and rally.status().splitDelta > 0, 'slower finish keeps personal best')

pos.lat, pos.speed = 0, 0
T.check(rally.start(), 'can start a penalty run')
rally.onUpdate(3, 3)
pos.lat = .0005
rally.onUpdate(.1, .1)
T.check(rally.status().state == 'running' and rally.status().penalty == 30
  and rally.status().nextCheckpoint == 1 and rally.status().elapsed > 30, 'jump adds penalty without checkpoint')
rally.onUpdate(.1, .1)
T.check(rally.status().nextCheckpoint == 1, 'landing inside checkpoint does not count')
pos.lat, pos.speed = .0001, 100
rally.onUpdate(1, 1)
T.check(rally.status().nextCheckpoint == 1, 'leaving the checkpoint does not count')
pos.lat = .0007
rally.onUpdate(1, 1)
T.check(rally.status().nextCheckpoint == 2 and rally.status().splitDelta > 30,
  're-entering counts checkpoint with penalty in split')
pos.lat = .0012
rally.onUpdate(1, 1)
T.check(rally.status().state == 'finished' and rally.status().bestTime == firstBest,
  'penalized finish does not replace faster best')

pos.lat, pos.speed = 0, 0
T.check(rally.start(), 'can retry at start')
rally.onVehicleSwitched(7, 8)
T.check(rally.status().state == 'idle' and actions[#actions][2] == false, 'switch cancels and releases')
T.check(rally.teleport(), 'can teleport again')
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.start(), 'can start again')
rally.onUpdate(3, 3)
rebasing = true
rally.onUpdate(.1, .1)
rebasing = false
rally.onBeamNGEarthRebased({ purpose = 'rebase' })
T.check(rally.status().state == 'running' and math.abs(rally.status().elapsed - .1) < .001,
  'rebase preserves run and simulation time')
connected = false
rally.onUpdate(1, 1)
T.check(rally.status().state == 'idle', 'disconnect cancels')
connected = true
pos.lat, pos.speed = 0, 0
T.check(rally.teleport(), 'teleport after disconnect')
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.start(), 'start before release failure')
releaseFails = true
rally.onUpdate(3, 3)
T.check(rally.status().state == 'idle' and rally.status().held, 'release failure is visible and retains hold')
releaseFails = false
T.check(rally.cancel() and not rally.status().held, 'cancel retries release')

T.check(rally.teleport(), 'can retry teleport after release')
rally.onUpdate(181, 1)
T.check(rally.status().state == 'idle' and rally.status().message:find('did not load', 1, true),
  'teleport timeout is reported')
rally.onExtensionLoaded()
T.check(rally.status().bestTime == firstBest, 'personal best is restored after extension reload')

-- Post-teleport auto-alignment onto GPS route road & direction (runs once when routeReady becomes true)
local alignedPos, alignedRot, alignCalls = nil, nil, 0
quatFromDir = function(d) return { dx = d.x, dy = d.y } end
spawn = { safeTeleport = function(_, p, r) alignedPos, alignedRot, alignCalls = p, r, alignCalls + 1; return true end }
beamngEarth_api.gpsRoute = function() return { points = { { 0, 0 }, { .001, 0 } } } end
beamngEarth_api.toGame = function(lat, lon) return lon * 111195, lat * 111195, 0 end
pos.lat, pos.lon, pos.speed = 0, 0, 5
routeVersion = 0
T.check(rally.teleport(), 'teleport for alignment check')
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(alignCalls == 0, 'alignment waits until GPS route is ready')
routeVersion = 1
rally.onUpdate(.1, .1)
T.check(alignCalls == 0, 'alignment waits while vehicle is still moving (>2 m/s)')
pos.speed = 0
rally.onUpdate(.1, .1)
T.check(alignCalls == 1 and alignedRot and alignedRot.dy > 0.9, 'aligns car to GPS route direction once settled')
rally.onUpdate(.1, .1)
T.check(alignCalls == 1, 'alignment runs only once per teleport')

-- Bridge elevation preservation via castRayStatic
local origPose, origGround = beamngEarth_api.pose, beamngEarth_api.groundHeight
beamngEarth_api.pose = function() return { lat = 0, lon = 0, speed = 0, camera = false, z = 25, alt = 25, anchorLat = 0, anchorLon = 0 } end
beamngEarth_api.groundHeight = function() return 0, 'terrain' end
castRayStatic = function(origin) return origin.z - 24.8 end
alignedPos, alignCalls = nil, 0
T.check(rally.teleport(), 'teleport onto bridge for elevation check')
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(alignCalls == 1 and alignedPos and alignedPos.z > 24, 'bridge alignment stays on deck instead of dropping to terrain')
castRayStatic = nil
beamngEarth_api.pose, beamngEarth_api.groundHeight = origPose, origGround

-- Ad-hoc Current GPS Route mode (select 0): ready without teleport, auto-checkpoints, skips personal bests
T.check(rally.select(0) and rally.status().gpsMode == true and rally.status().routeReady == true and not rally.status().canTeleport,
  'Current GPS Route is ready without teleport when a GPS route exists')
local savedBefore = savedScores
T.check(rally.start() and rally.status().state == 'countdown' and rally.status().checkpointCount >= 1,
  'can start Current GPS Route directly without teleport')
rally.onUpdate(3, 3)
pos.lat, pos.speed = .0012, 100
rally.onUpdate(1, 1)
T.check(rally.status().state == 'finished' and savedScores == savedBefore and rally.status().canTeleport,
  'ad-hoc GPS finish does not pollute saved personal bests and enables retry teleport')
pos.speed = 0
T.check(not rally.start(), 'cannot restart Current GPS Route while already at destination')
T.check(rally.select(1) and rally.select(0) and not rally.status().canTeleport,
  'switching stages clears stale adhocStage')

-- Estimate Par clears on cancel and on finish (after computing parMedal)
pos.lat, pos.lon, pos.speed = 0, 0, 0
T.check(rally.estimatePar() and rally.status().parTarget ~= nil, 'estimatePar populates parTarget')
T.check(rally.start() and rally.cancel() and rally.status().parTarget == nil and rally.status().parMedal == nil,
  'cancel clears parTarget and parMedal')
T.check(rally.estimatePar() and rally.status().parTarget ~= nil, 'estimatePar populates parTarget before finish')
T.check(rally.start(), 'starts stage with parTarget')
rally.onUpdate(3, 3)
pos.lat, pos.speed = .0012, 100
rally.onUpdate(1, 1)
T.check(rally.status().state == 'finished' and rally.status().parMedal ~= nil and rally.status().parTarget == nil,
  'finish computes parMedal and clears parTarget so it does not carry over')
pos.lat, pos.lon, pos.speed = 0, 0, 0

-- Roster fallback when gameplay_vehiclePerformance is not loaded (freeroam)
do
  local roster = require('earthRally/roster')
  local prevCV, prevPerf, prevExt = _G.core_vehicles, _G.gameplay_vehiclePerformance, _G.extensions
  local loadedPerf = false
  _G.gameplay_vehiclePerformance = nil
  _G.extensions = { load = function(name) if name == 'gameplay_vehiclePerformance' then loadedPerf = true end end }
  _G.core_vehicles = {
    getModelList = function()
      return {
        models = {
          { key = 'vivace', Type = 'Car', Name = 'Cherrier Vivace' },
          { key = 'sunburst', Type = 'Car', Name = 'Hirochi Sunburst' },
          { key = 'etk800', Type = 'Car', Name = 'ETK 800' },
          { key = 'covet', Type = 'Car', Name = 'Ibishu Covet' },
        },
      }
    end,
    getModel = function(k)
      local m = {
        vivace = { model = { Name = 'Cherrier Vivace' }, configs = {
          rally_asphalt = { key = 'rally_asphalt', Configuration = 'Rally Asphalt', ['Config Type'] = 'Factory', Power = 420, Weight = 1280 },
        } },
        sunburst = { model = { Name = 'Hirochi Sunburst' }, configs = {
          rally_gravel = { key = 'rally_gravel', Configuration = 'Rally Gravel', ['Config Type'] = 'Factory', Power = 410, Weight = 1270 },
          drag = { key = 'drag', Configuration = 'Drag', ['Config Type'] = 'Drag', Power = 900, Weight = 1200 },
        } },
        etk800 = { model = { Name = 'ETK 800' }, configs = {
          ttsport = { key = 'ttsport', Configuration = 'ttSport', ['Config Type'] = 'Factory', Power = 470, Weight = 1480 },
        } },
        covet = { model = { Name = 'Ibishu Covet' }, configs = {
          dx = { key = 'dx', Configuration = 'DX', ['Config Type'] = 'Factory', Power = 90, Weight = 980 },
        } },
      }
      return m[k]
    end,
  }
  local pVeh = { getID = function() return 10 end, JBeam = 'vivace', partConfig = 'vehicles/vivace/rally_asphalt.pc' }
  local res = roster.pick(pVeh, 2, 'match')
  T.check(loadedPerf, 'roster attempts to load gameplay_vehiclePerformance on demand')
  T.check(res.playerClass == 'B' or res.playerClass == 'A', 'roster estimates player class from Power/Weight fallback')
  T.check(#res.specs == 2 and res.specs[1].model ~= 'vivace' and res.specs[2].model ~= 'vivace'
    and res.specs[1].model ~= res.specs[2].model,
    'match mode picks distinct rival models without gameplay_vehiclePerformance')
  local resD = roster.pick(pVeh, 1, 'D')
  T.check(#resD.specs == 1 and resD.specs[1].model == 'covet', 'explicit class D picks low-PI car via fallback')
  local customVeh = { getID = function() return 11 end, JBeam = 'vivace', partConfig = '{"parts":{}}' }
  local resCustom = roster.pick(customVeh, 2, 'match')
  T.check(#resCustom.specs == 2 and resCustom.specs[1].model ~= 'vivace' and resCustom.specs[2].model ~= 'vivace',
    'match mode with serialized custom partConfig still picks distinct rivals')
  _G.core_vehicles, _G.gameplay_vehiclePerformance, _G.extensions = prevCV, prevPerf, prevExt
end

-- Alignment retry when groundHeight initially returns non-terrain ('land')
do
  local origGround = beamngEarth_api.groundHeight
  local kind = 'land'
  beamngEarth_api.groundHeight = function() return 0, kind end
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  T.check(rally.teleport(), 'teleport for retry alignment check')
  rally.onBeamNGEarthTeleported()
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 0, 'alignment defers when groundHeight is not terrain yet')
  kind = 'terrain'
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1 and alignedRot and alignedRot.dy > 0.9, 'alignment retries and succeeds once terrain loads')
  beamngEarth_api.groundHeight = origGround
end

-- Alignment skips OSRM initial U-turn stub (car faces outbound route, not 180 deg backwards)
do
  local origRoute = beamngEarth_api.gpsRoute
  -- Route goes 20 m south (wrong way), U-turns, and goes north past start
  beamngEarth_api.gpsRoute = function()
    return { points = {
      { 0, 0 },
      { -20 / 111195, 0 },
      { -20 / 111195, 4 / 111195 },
      { 0, 4 / 111195 },
      { 100 / 111195, 4 / 111195 },
    } }
  end
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  T.check(rally.teleport(), 'teleport for U-turn stub alignment check')
  rally.onBeamNGEarthTeleported()
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1 and alignedRot and alignedRot.dy > 0.9,
    'aligns car facing outbound north direction instead of backwards U-turn stub')
  beamngEarth_api.gpsRoute = origRoute
end

-- Alignment skips 90-degree perpendicular connector spur onto main road
do
  local origRoute = beamngEarth_api.gpsRoute
  -- Route starts 10 m east (90 deg connector) then turns north along main road
  beamngEarth_api.gpsRoute = function()
    return { points = {
      { 0, 0 },
      { 0, 10 / 111195 },
      { 100 / 111195, 10 / 111195 },
    } }
  end
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  T.check(rally.teleport(), 'teleport for 90-deg spur alignment check')
  rally.onBeamNGEarthTeleported()
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1 and alignedRot and alignedRot.dy > 0.9,
    'aligns car along main road instead of 90-deg start connector')
  beamngEarth_api.gpsRoute = origRoute
end

-- Teleport forward (+50m) uses local safeTeleport without api.teleport and with no run penalty
do
  local earthTeleports = 0
  local origEarthTp = beamngEarth_api.teleport
  local origRoute = beamngEarth_api.gpsRoute
  beamngEarth_api.teleport = function() earthTeleports = earthTeleports + 1; return true end
  -- Route runs due east for 200 m
  beamngEarth_api.gpsRoute = function()
    return { points = { { 0, 0 }, { 0, 200 / 111195 } } }
  end
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  local okFwd, whyFwd = rally.teleportForward()
  T.check(okFwd == true, 'teleportForward succeeds in ready state: ' .. tostring(whyFwd))
  T.check(earthTeleports == 0, 'teleportForward does not call api.teleport (no map reload)')
  T.check(alignCalls == 1 and alignedPos and math.abs(alignedPos.x - 50) < 1 and alignedRot and alignedRot.dx > 0.9,
    'teleportForward moves 50 m along route facing east')

  -- Near end of route: direction stays east (not degenerate north)
  pos.lat, pos.lon = 0, 190 / 111195
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  T.check(rally.teleportForward() == true, 'teleportForward near end of route clamps to end')
  T.check(alignCalls == 1 and alignedRot and alignedRot.dx > 0.9,
    'teleportForward at route end preserves east tangent instead of due north')

  -- During an active run: teleportForward incurs NO 30-second position-jump penalty
  beamngEarth_api.gpsRoute = origRoute
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  T.check(rally.start(), 'start stage for running teleportForward test')
  rally.onUpdate(3, 3)
  T.check(rally.status().state == 'running', 'stage is running')
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  T.check(rally.teleportForward() == true, 'teleportForward allowed while running')
  T.check(alignCalls == 1 and alignedPos and math.abs(alignedPos.y - 50) < 1, 'teleports 50 m north while running')
  pos.lat = 50 / 111195
  rally.onUpdate(0.1, 0.1)
  T.check(rally.status().penalty == 0 and rally.status().state == 'running',
    'teleportForward during run adds zero jump penalty')
  rally.cancel()

  -- Refuses when terrain ahead is not loaded
  local origGround = beamngEarth_api.groundHeight
  beamngEarth_api.groundHeight = function() return 0, 'land' end
  local okLand, whyLand = rally.teleportForward()
  T.check(not okLand and whyLand:find('Terrain ahead', 1, true), 'teleportForward refuses when ahead is not terrain')
  beamngEarth_api.groundHeight = origGround
  beamngEarth_api.teleport = origEarthTp
end

-- Stage 1 immediate road alignment (before GPS is ready) + Stage 2 GPS refinement after >30s wait
do
  local origMap = _G.map
  local origRoute = beamngEarth_api.gpsRoute
  local curCarDir = vec3(0, 1, 0)
  local curCarPos = vec3(0, 0, 0)
  car.getDirectionVector = function() return curCarDir end
  car.getPosition = function() return curCarPos end
  _G.map = {
    getMap = function()
      return {
        nodes = {
          n1 = { pos = vec3(0, -10, 0), links = { n2 = { oneWay = false } } },
          n2 = { pos = vec3(0, 20, 0), links = { n1 = { oneWay = false } } },
        },
      }
    end,
    findClosestRoad = function() return 'n1', 'n2', 2 end,
  }
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  pos.lat, pos.lon, pos.speed = 0, 0, 0
  routeVersion = 0 -- GPS not ready yet!
  T.check(rally.teleport(), 'teleport when GPS is not ready yet')
  rally.onBeamNGEarthTeleported()
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1 and alignedRot and alignedRot.dy > 0.9,
    'Stage 1 aligns immediately to closest road facing checkpoint 1 without waiting for GPS')
  -- Simulate GPS taking 40 seconds (> 15s ALIGN_TIMEOUT_S) to plan in a new area
  rally.onUpdate(20, 20)
  rally.onUpdate(20, 20)
  T.check(alignCalls == 1, 'Stage 1 runs only once while waiting for GPS')
  -- GPS finally arrives heading east (e.g. switchback); Stage 2 refines heading!
  curCarDir = vec3(0, 1, 0)
  beamngEarth_api.gpsRoute = function()
    return { points = { { 0, 0 }, { 0, 100 / 111195 } } }
  end
  routeVersion = 1
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 2 and alignedRot and alignedRot.dx > 0.9,
    'Stage 2 refines alignment once GPS finally arrives even after 40s wait')

  -- If Stage 1 already aligned within 20 deg of GPS route, Stage 2 skips redundant teleport
  alignedPos, alignedRot, alignCalls = nil, nil, 0
  routeVersion = 0
  beamngEarth_api.gpsRoute = origRoute -- north, matching road n1->n2
  curCarDir = vec3(0, 1, 0)
  curCarPos = vec3(0, 0, 0)
  T.check(rally.teleport(), 'teleport for already-aligned Stage 2 skip check')
  rally.onBeamNGEarthTeleported()
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1, 'Stage 1 aligns to north road')
  routeVersion = 1
  rally.onUpdate(0.5, 0.5)
  T.check(alignCalls == 1, 'Stage 2 skips redundant teleport when Stage 1 already matches GPS heading')

  car.getDirectionVector, car.getPosition = nil, nil
  _G.map = origMap
  beamngEarth_api.gpsRoute = origRoute
end

print(string.format('earth rally: %d passed, %d failed', T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
