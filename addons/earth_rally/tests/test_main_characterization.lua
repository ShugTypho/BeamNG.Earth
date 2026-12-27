local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path

local T = { passed = 0, failed = 0 }
local function check(ok, label)
  if ok then T.passed = T.passed + 1 else T.failed = T.failed + 1; print('FAIL: ' .. label) end
end

local M_PER_DEG = 111195
function vec3(x, y, z) return { x = x, y = y, z = z or 0 } end
function ColorF(r, g, b, a) return { r = r, g = g, b = b, a = a } end
function quatFromDir(d, u) return { dir = d, up = u } end

local function makeGeoLine(count, stepM)
  local pts = {}
  for i = 0, count - 1 do pts[#pts + 1] = { lat = (i * stepM) / M_PER_DEG, lon = 0 } end
  return pts
end

-- Part A: Real earthRally/rival + stages for API surface, GPS mode, alignment
local sampleStages = { stages = { {
  name = 'Stage One', start = { lat = 0, lon = 0 },
  checkpoints = {
    { lat = 500 / M_PER_DEG, lon = 0, radius = 25, name = 'CP 1' },
    { lat = 1000 / M_PER_DEG, lon = 0, radius = 25, name = 'Finish' },
  },
} } }

local pos = { lat = 0, lon = 0, z = 0, speed = 0, camera = false }
local ready, connected, inWorld, rebasing = true, true, true, false
local gpsState, gpsPts, groundZ, groundKind = nil, nil, 0, 'terrain'
local rayCalls, rayHit, safeTeleports, freezeCalls, savedScores = {}, nil, {}, {}, nil
local car = { JBeam = 'sunburst', partConfig = 'cfg_base', getID = function() return 42 end }

function getPlayerVehicle() return car end
function getObjectByID(id) if id == 42 then return car end end
function jsonReadFile(path)
  if path == '/settings/earthRally-scores.json' then return savedScores end
  return sampleStages
end
function jsonWriteFile(path, data)
  if path == '/settings/earthRally-scores.json' then savedScores = data end
  return true
end
FS = {
  fileExists = function(_, path) return path == '/settings/earthRally-scores.json' and savedScores ~= nil end,
  directoryExists = function() return true end,
  directoryCreate = function() return true end,
}
debugDrawer = { drawLineInstance = function() end }
core_vehicleBridge = {
  executeAction = function(_, action, value) freezeCalls[#freezeCalls + 1] = { action = action, value = value }; return true end,
}
spawn = {
  safeTeleport = function(v, pVec, q) safeTeleports[#safeTeleports + 1] = { v = v, pos = pVec, q = q }; return true end,
}
function castRayStatic(origin, dirVec, length)
  rayCalls[#rayCalls + 1] = { origin = origin, dir = dirVec, length = length }
  return rayHit or (length + 1)
end

beamngEarth_api = {
  version = function() return 1, 13 end,
  has = function() return true end,
  ready = function() return ready end,
  inWorld = function() return inWorld end,
  connected = function() return connected end,
  rebasing = function() return rebasing end,
  pose = function() return { lat = pos.lat, lon = pos.lon, z = pos.z, speed = pos.speed, camera = pos.camera } end,
  toGame = function(lat, lon) return lon * M_PER_DEG, lat * M_PER_DEG, 0 end,
  groundHeight = function() return groundZ, groundKind end,
  teleport = function() return true end,
  gpsSetRoute = function(points)
    local wps = {}
    for i = 1, #points - 1 do wps[i] = points[i] end
    gpsState = {
      lat = points[#points].lat, lon = points[#points].lon, name = points[#points].name,
      routeVersion = 1, planning = false, waypoints = wps,
    }
    return true
  end,
  gps = function() return gpsState end,
  gpsRoute = function() return gpsPts and { points = gpsPts } or nil end,
}

local main = require('earthRally/main')

-- 1. Complete exported M.* API surface
local expectedExports = {
  'reload', 'select', 'teleport', 'start', 'race', 'watch', 'cancel', 'status', 'raceStatus',
  'setAggression', 'setAvoidCars', 'setRacing', 'setRubberBand', 'setAiParams',
  'setPedalAssist', 'setCustomDriver', 'setRacingLine', 'setParam', 'setDebugDraw', 'applyPreset',
  'setRivalCount', 'setOpponentMode',
  'onBeamNGEarthTeleported', 'onBeamNGEarthRebased', 'onBeamNGEarthContentChanged',
  'onVehicleMapmgrUpdate', 'onRivalStalePath', 'onDriverTelemetry',
  'onVehicleSwitched', 'onVehicleDestroyed', 'onUpdate', 'onClientEndMission',
  'onExtensionLoaded', 'onExtensionUnloaded',
}
for _, fn in ipairs(expectedExports) do check(type(main[fn]) == 'function', 'export M.' .. fn .. ' exists') end

main.onExtensionLoaded()

-- 2. alignVehicleToRoute with elevated bridge castRayStatic hit & normal terrain
pos = { lat = 0, lon = 0, z = 12, speed = 0, camera = false }
groundZ, groundKind, rayHit, gpsPts = 2, 'terrain', 2.5, makeGeoLine(20, 50)
check(main.teleport() == true, 'stage teleport starts')
main.onBeamNGEarthTeleported()
main.onUpdate(0.5, 0.5)
check(main.status().state == 'ready', 'stage enters ready after teleport')
check(#rayCalls >= 1 and rayCalls[#rayCalls].origin.z == 14 and rayCalls[#rayCalls].length == 15,
  'elevated bridge casts ray from p.z + 2 with min length 15')
check(#safeTeleports >= 1 and math.abs(safeTeleports[#safeTeleports].pos.z - 12.0) < 1e-6,
  'safeTeleport places vehicle at hitZ + 0.5 on elevated bridge')

pos.z, groundZ, rayHit = 2.5, 2.0, 1.5
local prevTp = #safeTeleports
check(main.teleport() == true, 'second teleport starts')
main.onBeamNGEarthTeleported()
main.onUpdate(0.5, 0.5)
check(#safeTeleports == prevTp + 1 and math.abs(safeTeleports[#safeTeleports].pos.z - 3.5) < 1e-6,
  'normal terrain alignment uses groundHeight + 2.5 rayTop')

-- 3. Ad-hoc GPS route mode
pos, gpsState, gpsPts = { lat = 0, lon = 0, z = 0, speed = 0, camera = false }, nil, nil
check(main.select(0) == true, 'select(0) enters GPS mode')
local st0 = main.status()
check(st0.gpsMode == true and st0.canTeleport == false and st0.routeReady == false, 'GPS mode initial status flags')
local okTp, errTp = main.teleport()
check(not okTp and errTp == 'Plot a GPS route on the map and press Start.', 'teleport before ad-hoc stage rejected')
local okNoGps, errNoGps = main.start()
check(not okNoGps and errNoGps == 'Plot a GPS route on the map first.', 'start without GPS route rejected')

gpsState = { lat = 30 / M_PER_DEG, lon = 0, name = 'Short', routeVersion = 1, planning = false }
gpsPts = makeGeoLine(4, 10)
local okShort, errShort = main.start()
check(not okShort and errShort == 'The GPS route is too short or not ready yet.', 'short GPS route rejected')

gpsPts = makeGeoLine(51, 100) -- 5000 m -> 2 intermediate + 1 finish = 3 checkpoints
gpsState = { lat = gpsPts[#gpsPts].lat, lon = 0, name = 'Mountain Pass', routeVersion = 1, planning = false }
check(main.status().routeReady == true and main.status().gpsName == 'Mountain Pass', 'GPS routeReady and gpsName exposed')

pos.lat = gpsPts[#gpsPts].lat
local okAtEnd, errAtEnd = main.start()
check(not okAtEnd and errAtEnd == 'Already at the GPS destination. Plot a new route or teleport to retry.',
  'already at GPS destination rejected')

pos.lat = 0
check(main.start() == true, 'ad-hoc GPS start succeeds without teleport')
local stRun = main.status()
check(stRun.state == 'countdown' and stRun.checkpointCount == 3 and stRun.canTeleport == true,
  'ad-hoc GPS builds 3 checkpoints and enables canTeleport')
main.onUpdate(3, 3)
check(main.status().state == 'running', 'ad-hoc GPS transitions to running')

savedScores = nil
for i = 1, 50 do
  pos.lat, pos.speed = (i * 100) / M_PER_DEG, 50
  main.onUpdate(2.5, 2.5)
end
check(main.status().state == 'finished' and savedScores == nil, 'ad-hoc GPS finishes without saving personal best')

pos.speed = 0
check(main.teleport() == true and main.status().state == 'teleporting', 'teleport to ad-hoc start starts teleporting')
pos.lat = 0
main.onBeamNGEarthTeleported()
main.onUpdate(0.5, 0.5)
check(main.status().state == 'ready', 'ad-hoc teleport reaches ready')
check(main.start() == true, 'ad-hoc restart after teleport succeeds')
main.cancel()

-- Part B: Mocked rival/roster/aitest/startzone for pack, watch, hooks, unload
local events, mockRivals, mockConfigs = {}, {}, {}

local function makeMockRival(idx)
  local cfg = {
    aggression = 1.0, avoidCars = true, racing = true, rubberBand = false,
    aiParams = true, pedalAssist = true, customDriver = false, racingLine = false,
  }
  local s = {
    idx = idx, ready = true, state = 'racing', label = 'Rival #' .. idx, gap = 0, finishTime = nil,
    splits = {}, className = 'B', pi = 500 + idx * 10, geo = { lat = 0, lon = 0 }, id = 100 + idx,
    crashes = 0, telEnabled = false, revs = 0, updates = 0, driverTelCalls = 0,
    rebasedCalls = 0, graphCalls = 0, mapCalls = 0, replanCalls = 0,
  }
  local inst = { _s = s }
  function inst.spawn(_, _, _, _, _, spec) s.lastSpec = spec; events[#events + 1] = 'spawn:' .. idx; return true end
  function inst.attach() events[#events + 1] = 'attach:' .. idx; return true end
  function inst.isReady() return s.ready end
  function inst.revForLaunch() s.revs = s.revs + 1 end
  function inst.go() events[#events + 1] = 'go:' .. idx; return true end
  function inst.update(_, _, _, _, _, nearby) s.updates = s.updates + 1; s.lastNearby = nearby; return true end
  function inst.despawn() events[#events + 1] = 'despawn:' .. idx end
  function inst.setTelemetry(on) s.telEnabled = on; events[#events + 1] = 'setTelemetry:' .. tostring(on) end
  function inst.onDriverTelemetry(vid, st) s.driverTelCalls = s.driverTelCalls + 1; s.lastDriverTel = { vid = vid, st = st } end
  function inst.telemetry() return { s = 120, total = 1000, crashes = s.crashes, speed = 25, vLat = 0, roadDist = 1, diag = {} } end
  function inst.track() return { total = 1000, pts = makeGeoLine(5, 250) } end
  function inst.aiConfig() return { aggression = cfg.aggression } end
  function inst.copySettingsFrom(other) s.copiedFrom = other; events[#events + 1] = 'copySettings:' .. idx end
  function inst.rebased() s.rebasedCalls = s.rebasedCalls + 1 end
  function inst.graphChanged() s.graphCalls = s.graphCalls + 1 end
  function inst.onMapUpdate() s.mapCalls = s.mapCalls + 1 end
  function inst.requestReplan() s.replanCalls = s.replanCalls + 1 end
  function inst.status()
    return {
      state = s.state, label = s.label, gap = s.gap, finishTime = s.finishTime, splits = s.splits,
      className = s.className, pi = s.pi, geo = s.geo, id = s.id, checkpoints = 0, holding = false,
      aggression = cfg.aggression, avoidCars = cfg.avoidCars, racing = cfg.racing, rubberBand = cfg.rubberBand,
      aiParams = cfg.aiParams, pedalAssist = cfg.pedalAssist, customDriver = cfg.customDriver, racingLine = cfg.racingLine,
    }
  end
  function inst.setAggression(v) cfg.aggression = v; return true end
  function inst.setAvoidCars(v) cfg.avoidCars = v; return true end
  function inst.setRacing(v) cfg.racing = v; return true end
  function inst.setRubberBand(v) cfg.rubberBand = v; return true end
  function inst.setAiParams(v) cfg.aiParams = v; return true end
  function inst.setPedalAssist(v) cfg.pedalAssist = v; return true end
  function inst.setCustomDriver(v) cfg.customDriver = v; return true end
  function inst.setRacingLine(v) cfg.racingLine = v; return true end
  function inst.setParam() return true end
  function inst.setDebugDraw() return true end
  function inst.applyPreset() return true end
  mockRivals[#mockRivals + 1], mockConfigs[idx] = inst, cfg
  return inst
end

local realRival = require('earthRally/rival')
package.loaded['earthRally/rival'] = {
  DRIVE_INTERVAL_S = 1.0, track = realRival.track, progress = realRival.progress,
  pointAt = realRival.pointAt, direction = realRival.direction,
  new = function() return makeMockRival(#mockRivals + 1) end,
}
package.loaded['earthRally/roster'] = {
  MAX_RIVALS = 5, MODES = { match = true, mirror = true, B = true },
  pick = function(_, count)
    local specs = {}
    for i = 1, count do specs[i] = { model = 'car' .. i, label = 'AI ' .. i } end
    return { playerClass = 'B', playerPI = 520.4, specs = specs }
  end,
}

local aitestCalls, aitestWarning = {}, nil
package.loaded['earthRally/aitest'] = {
  routeMeta = function(name) return { routeId = 'meta_' .. tostring(name) } end,
  new = function()
    return {
      start = function(name) events[#events + 1] = 'aitest.start'; aitestCalls.started = name end,
      noteCrash = function() events[#events + 1] = 'aitest.noteCrash'; aitestCalls.crashes = (aitestCalls.crashes or 0) + 1 end,
      tick = function() aitestCalls.ticks = (aitestCalls.ticks or 0) + 1 end,
      finish = function(status) events[#events + 1] = 'aitest.finish:' .. status; aitestCalls.finished = status end,
      cancel = function() events[#events + 1] = 'aitest.cancel' end,
      summary = function() return { warning = aitestWarning } end,
    }
  end,
}
package.loaded['earthRally/startzone'] = {
  new = function() return { draw = function() return true end, clear = function() events[#events + 1] = 'startzone.clear' end } end,
}

for k in pairs(package.loaded) do
  if k == 'earthRally/main' or k:sub(1, 16) == 'earthRally/main/' then package.loaded[k] = nil end
end
core_vehicleBridge = {
  executeAction = function(_, _, value) events[#events + 1] = 'freeze:' .. tostring(value); return true end,
}

local m2 = require('earthRally/main')
m2.onExtensionLoaded()

local function prepStageReady()
  pos, gpsPts = { lat = 0, lon = 0, z = 0, speed = 0, camera = false }, makeGeoLine(21, 50)
  m2.teleport()
  m2.onBeamNGEarthTeleported()
  m2.onUpdate(0.5, 0.5)
end
local function idxOf(tbl, val)
  for i, v in ipairs(tbl) do if v == val then return i end end
  return nil
end

-- 4. Multi-rival pack standings, ordinal, aheadGap/behindGap, revForLaunch, fan-out
check(not m2.setRivalCount(1.5), 'fractional rival count rejected')
check(m2.setRivalCount(4) == true and m2.status().rivalCount == 4, 'setRivalCount(4) accepted')
check(not m2.setOpponentMode('invalid'), 'invalid opponent mode rejected')
check(m2.setOpponentMode('match') == true and m2.status().opponentMode == 'match', 'setOpponentMode accepted')

prepStageReady()
events = {}
check(m2.start() == true, 'pack race starts with 4 rivals')
check(m2.status().message == 'Placing 4 rivals...', 'multi-rival placing message')
check(mockRivals[1]._s.lastSpec.slot == 1 and mockRivals[1]._s.lastSpec.packSize == 4, 'slot 1 metadata')
check(math.abs(mockRivals[1]._s.lastSpec.aggressionOffset - (-0.06)) < 1e-6, 'slot 1 aggOffset -0.06')
check(math.abs(mockRivals[4]._s.lastSpec.aggressionOffset - 0.06) < 1e-6, 'slot 4 aggOffset +0.06')
check(math.abs(mockRivals[2]._s.lastSpec.driveOffset - 0.25) < 1e-6, 'staggered driveOffset')
check(mockRivals[2]._s.copiedFrom == mockRivals[1], 'extra rivals copy settings from primary')

check(m2.setAggression(1.3) == true, 'setAggression fans out')
check(mockConfigs[1].aggression == 1.3 and mockConfigs[4].aggression == 1.3, 'all rivals updated')

m2.onUpdate(2.2, 2.2)
check(mockRivals[1]._s.revs == 1 and mockRivals[4]._s.revs == 1, 'revForLaunch called at <= 1.0 s')
m2.onUpdate(0.8, 0.8)
check(m2.status().state == 'running', 'pack race enters running')

mockRivals[1]._s.finishTime, mockRivals[1]._s.label = 10.0, 'FastBot'
mockRivals[2]._s.gap, mockRivals[2]._s.label = 40, 'AheadBot'
mockRivals[3]._s.gap, mockRivals[3]._s.label = -25, 'BehindBot'
mockRivals[4]._s.state, mockRivals[4]._s.gap, mockRivals[4]._s.label = 'lost', 999, 'LostBot'

local rs = m2.raceStatus()
check(rs.count == 4 and rs.total == 5 and rs.position == 3, 'raceStatus position counts finished + ahead')
check(rs.aheadGap == 40 and rs.behindGap == -25, 'raceStatus computes closest aheadGap and behindGap')

m2.onUpdate(0.5, 0.5)
check(mockRivals[1]._s.lastNearby ~= nil and #mockRivals[1]._s.lastNearby >= 2, 'nearby pack passed to rival.update')

pos.lat, pos.speed = 500 / M_PER_DEG, 100
m2.onUpdate(5, 5)
pos.lat, pos.speed = 1000 / M_PER_DEG, 100
m2.onUpdate(5, 5)
local finRace = m2.raceStatus()
check(m2.status().state == 'finished' and finRace and finRace.standings and #finRace.standings == 5,
  'pack finish produces 5-row standings')
check(finRace.standings[1].name == 'FastBot' and finRace.standings[2].isPlayer == true,
  'standings sorts finished entrants by finishTime')
check(finRace.standings[3].name == 'AheadBot' and finRace.standings[4].name == 'BehindBot'
  and finRace.standings[5].name == 'LostBot' and finRace.standings[5].lost == true,
  'standings sorts active by gap desc and puts lost last')
check(finRace.result and finRace.result:find('Finished 2nd / 5', 1, true) ~= nil, 'ordinal formatting in raceResult')

-- 5. Watch AI lifecycle
m2.setRivalCount(0)
prepStageReady()
events, aitestCalls = {}, {}
check(m2.watch() == true and m2.status().watchMode == true, 'watch() starts watch mode')
check(m2.status().message == 'AI taking over...', 'watch countdown message')
m2.onUpdate(3, 3)
check(m2.status().state == 'running' and m2.status().message == 'Watching AI...', 'watch enters running')
check(aitestCalls.started == 'Stage One', 'aitest.start called on go')
check(mockRivals[1]._s.telEnabled == true, 'rival.setTelemetry(true) enabled on go')

m2.onDriverTelemetry(42, { throttle = 1 })
check(mockRivals[1]._s.driverTelCalls == 1, 'onDriverTelemetry forwarded in watchMode')

mockRivals[1]._s.crashes = 2
m2.onUpdate(0.5, 0.5)
check(aitestCalls.crashes == 2 and (aitestCalls.ticks or 0) >= 1, 'watch ticks aitest and notes crashes')

events = {}
m2.cancel()
local iFin, iTel, iDesp = idxOf(events, 'aitest.finish:cancelled'), idxOf(events, 'setTelemetry:false'), idxOf(events, 'despawn:1')
check(iFin and iTel and iDesp and iFin < iTel and iTel < iDesp,
  'watch cancel order: aitest.finish(cancelled) -> setTelemetry(false) -> despawnRivals')

local prevDriverCalls = mockRivals[1]._s.driverTelCalls
m2.onDriverTelemetry(42, { throttle = 0 })
check(mockRivals[1]._s.driverTelCalls == prevDriverCalls, 'onDriverTelemetry gated off outside watchMode')

prepStageReady()
events, aitestCalls, aitestWarning = {}, {}, nil
m2.watch()
m2.onUpdate(3, 3)
pos.lat, pos.speed = 500 / M_PER_DEG, 100
m2.onUpdate(1, 1)
pos.lat, pos.speed = 1000 / M_PER_DEG, 100
m2.onUpdate(1, 1)
check(m2.status().state == 'finished' and m2.status().watchMode == false, 'watch finishes cleanly')
check(m2.status().message:find('saved to telemetry', 1, true) ~= nil, 'watch finish message mentions telemetry')
check(aitestCalls.finished == 'finished', 'aitest.finish called with finished')

-- 6. Hooks & RIVAL_TIMEOUT
prepStageReady(); m2.start()
m2.onVehicleSwitched(999, 1000)
check(m2.status().state == 'countdown', 'unrelated vehicle switch ignored')
m2.onVehicleSwitched(42, 99)
check(m2.status().state == 'idle' and m2.status().message == 'Stage cancelled: vehicle changed.', 'onVehicleSwitched cancels')

prepStageReady(); m2.start()
m2.onVehicleDestroyed(999)
check(m2.status().state == 'countdown', 'unrelated vehicle destroy ignored')
m2.onVehicleDestroyed(42)
check(m2.status().state == 'idle' and m2.status().message == 'Stage cancelled: vehicle destroyed.', 'onVehicleDestroyed cancels')

prepStageReady(); m2.start()
m2.onBeamNGEarthRebased({ purpose = 'shift' })
check(m2.status().state == 'countdown', 'non-teleport rebase does not cancel')
m2.onBeamNGEarthRebased({ purpose = 'teleport' })
check(m2.status().state == 'idle' and m2.status().message == 'Stage cancelled: vehicle teleported.', 'teleport rebase cancels')

prepStageReady(); m2.start()
m2.onClientEndMission()
check(m2.status().state == 'idle' and m2.status().message == 'Stage ended.', 'onClientEndMission cancels')

m2.setRivalCount(1); prepStageReady()
mockRivals[1]._s.ready = false
m2.race()
m2.onUpdate(10, 1)
check(m2.status().state == 'countdown', 'waits while rival not ready under timeout')
m2.onUpdate(11, 1)
check(m2.status().state == 'idle' and m2.status().message == 'Stage cancelled: the rival did not load.', 'RIVAL_TIMEOUT cancels')
mockRivals[1]._s.ready = true

local bGraph, bMap, bReplan = mockRivals[1]._s.graphCalls, mockRivals[1]._s.mapCalls, mockRivals[1]._s.replanCalls
m2.onBeamNGEarthContentChanged({ kinds = { graph = true } })
m2.onVehicleMapmgrUpdate(42)
m2.onRivalStalePath(42)
check(mockRivals[1]._s.graphCalls == bGraph + 1 and mockRivals[1]._s.mapCalls == bMap + 1
  and mockRivals[1]._s.replanCalls == bReplan + 1, 'graph/map/stalePath hooks forward to primary rival')

-- 7. onExtensionUnloaded exact cleanup order
prepStageReady(); m2.race()
events = {}
m2.onExtensionUnloaded()
local uAi, uDesp, uZone, uRel = idxOf(events, 'aitest.cancel'), idxOf(events, 'despawn:1'), idxOf(events, 'startzone.clear'), idxOf(events, 'freeze:false')
check(uAi and uDesp and uZone and uRel and uAi < uDesp and uDesp < uZone and uZone < uRel,
  'onExtensionUnloaded order: aitest.cancel -> despawnRivals -> startzone.clear -> release')

print(string.format('Passed: %d, Failed: %d', T.passed, T.failed))
if T.failed > 0 then os.exit(1) end
