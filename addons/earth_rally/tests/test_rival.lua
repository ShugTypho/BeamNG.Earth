local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path
local T = { passed = 0, failed = 0 }
function T.check(ok, label)
  if ok then T.passed = T.passed + 1 else T.failed = T.failed + 1; print('FAIL: ' .. label) end
end
local M_PER_DEG = 6371000 * math.pi / 180

local rival = require('earthRally/rival')
local track = rival.track({ { lat = 0, lon = 0 }, { lat = 0, lon = 0 }, { lat = .01, lon = 0 }, { lat = .01, lon = .01 } })
T.check(track and #track.pts == 3, 'track drops duplicate points')
T.check(rival.track({ { lat = 0, lon = 0 } }) == nil, 'single point is not a track')
T.check(#rival.track({ { 0, 0 }, { .001, 0 } }).pts == 2, 'accepts the API\'s {lat, lon} pairs')
local s, i, d = rival.progress(track, { lat = .005, lon = .00001 })
T.check(math.abs(s - .005 * M_PER_DEG) < 1 and i == 1 and d < 2, 'progress projects onto the route')
s = rival.progress(track, { lat = .005, lon = 0 }, 2)
T.check(math.abs(s - .005 * M_PER_DEG) < 1, 'stale hint falls back to a full search')
local pt = rival.pointAt(track, .005 * M_PER_DEG)
T.check(math.abs(pt.lat - .005) < 1e-6 and math.abs(pt.lon) < 1e-9, 'pointAt interpolates')
T.check(rival.pointAt(track, 1e9).lon == .01, 'pointAt clamps to the end')

T.check(rival.paceSpeed(70, 30) == nil, 'no speed cap below pace threshold')
local midCap = rival.paceSpeed(110, 30)
T.check(midCap and midCap > 25.5 and midCap < 50, 'speed cap tapers between pace start and full')
T.check(math.abs(rival.paceSpeed(135, 30) - 25.5) < 1e-6, 'speed cap matches 85% of player speed at full pace')
T.check(rival.paceSpeed(150, 0) == rival.PACE_MIN_SPEED, 'speed cap respects minimum rolling speed')
T.check(rival.paceSpeed(90, 30, 2) == nil, 'pack slot 2 staggers paceSpeed start threshold')
T.check(math.abs(rival.paceScale(70) - 1.0) < 1e-6, 'paceScale is 1.0 below pace threshold')
local midScale = rival.paceScale(107.5)
T.check(midScale > rival.PACE_MIN_SCALE and midScale < 1.0, 'paceScale tapers smoothly between pace start and full')
T.check(math.abs(rival.paceScale(135) - rival.PACE_MIN_SCALE) < 1e-6, 'paceScale reaches PACE_MIN_SCALE at full pace')
T.check(math.abs(rival.paceScale(135, 1, true) - 1.0) < 1e-6, 'paceScale is 1.0 near finish')
T.check(math.abs(rival.paceScale(90, 2) - 1.0) < 1e-6, 'pack slot 2 staggers paceScale start threshold')
T.check(math.abs(rival.rubberBandSkill(0.80, 40) - 0.80) < 1e-6, 'rubberBandSkill leaves wheel-to-wheel deadzone untouched')
T.check(math.abs(rival.rubberBandSkill(0.80, -30) - 0.80) < 1e-6, 'rubberBandSkill leaves close behind deadzone untouched')
T.check(rival.rubberBandSkill(0.90, 135) < 0.75, 'rubberBandSkill eases skill down when ahead of player')
T.check(math.abs(rival.rubberBandSkill(0.65, 135) - 0.60) < 1e-6, 'rubberBandSkill floors ahead ease-off at 0.60')
T.check(math.abs(rival.rubberBandSkill(0.90, 135, 1, true) - 0.90) < 1e-6, 'rubberBandSkill exempts near-finish rival from ahead ease-off')
T.check(rival.rubberBandSkill(0.75, -90) > 0.85 and rival.rubberBandSkill(0.75, -90) < 1.0, 'rubberBandSkill boosts skill smoothly when behind player')
T.check(math.abs(rival.rubberBandSkill(0.75, -135) - 1.0) < 1e-6, 'rubberBandSkill reaches 1.00 at full behind catch-up')
T.check(rival.tailSpeed(track, 500) == rival.TAIL_SPEED_MAX, 'straight tail uses max exit speed')
T.check(rival.tailSpeed(track, .01 * M_PER_DEG) < 20, 'sharp 90-degree corner tail clamps exit speed')
T.check(rival.SPEED_PROFILE == 'ForwBack', 'default speed profile mode is ForwBack')
T.check(rival.PEDAL_ASSIST == true, 'pedal assist defaults to on')
T.check(math.abs(rival.dynamicAwareness(0.25, 30, nil) - 0.25) < 1e-6, 'dynamicAwareness keeps base below 40 m/s')
T.check(math.abs(rival.dynamicAwareness(0.25, 80, nil) - 0.0625) < 1e-6, 'dynamicAwareness scales by (40/v)^2 above 40 m/s')
T.check(math.abs(rival.dynamicAwareness(0.25, 120, nil) - 0.05) < 1e-6, 'dynamicAwareness clamps straight scaling to 0.05 floor')
T.check(math.abs(rival.dynamicAwareness(0.25, 60, 'side') - 0.35) < 1e-6, 'dynamicAwareness raises to 0.35 when side-by-side')
T.check(math.abs(rival.dynamicAwareness(0.50, 60, 'side') - 0.50) < 1e-6, 'dynamicAwareness preserves higher base when side-by-side')
T.check(math.abs(rival.dynamicAwareness(0.25, 60, 'inside') - 0.60) < 1e-6, 'dynamicAwareness raises to 0.60 when other car is on inside of bend')
T.check(math.abs(rival.dynamicAwareness(0.75, 60, 'inside') - 0.75) < 1e-6, 'dynamicAwareness preserves higher base on inside of bend')

local sample = { stages = { {
  name = 'Race', start = { lat = 0, lon = 0 },
  checkpoints = { { lat = .005, lon = 0, radius = 20 }, { lat = .01, lon = 0, radius = 20 } }
} } }
local pos = { lat = 0, speed = 0 }
local actions, spawned, deleted, commands, placed = {}, nil, false, {}, nil
local queries = 0
local kicked, rivalSpeed, rivalUp = nil, 30, 1
local rivalPos = { x = 0, y = -6, z = 0 }
local ids = { player = 7, rival = 9 }
local function mapVec(x, y, z) return { x = x, y = y, z = z } end
vec3 = mapVec
quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end
local car = { getID = function() return ids.player end, JBeam = 'sunburst', partConfig = 'cfg',
  getPosition = function() return mapVec(0, pos.lat * M_PER_DEG, 0) end }
local other = { getID = function() return ids.rival end,
  getPosition = function() return rivalPos end,
  queueLuaCommand = function(_, text) commands[#commands + 1] = text end,
  setPositionRotation = function(_, x, y) placed = { x = x, y = y }; rivalPos = mapVec(x, y, 0) end,
  applyClusterVelocityScaleAdd = function(_, _, _, vx, vy) kicked = { x = vx, y = vy } end,
  getVelocity = function() return mapVec(0, rivalSpeed, 0) end,
  getDirectionVectorUp = function() return mapVec(0, 0, rivalUp) end,
  delete = function() deleted = true end }
spawn = { safeTeleport = function(_, p) placed = { x = p.x, y = p.y }; rivalPos = mapVec(p.x, p.y, 0); return true end }
core_vehicles = { spawnNewVehicle = function(model, options)
  spawned = { model = model, options = options }
  deleted = false
  return other
end }
function getPlayerVehicle() return car end
function getObjectByID(id)
  if id == ids.player then return car end
  if id == ids.rival and not deleted then return other end
end
core_vehicleBridge = { executeAction = function(v, action, value)
  actions[#actions + 1] = { v == car and 'player' or 'rival', action, value }
end }
map = {
  nodes = {},
  findClosestRoad = function(p)
    queries = queries + 1
    map.nodes['N' .. queries] = { pos = p }
    return 'N' .. queries
  end,
  getMap = function() return { nodes = map.nodes } end
}
local savedScores
FS = { fileExists = function() return false end }
function jsonReadFile(path) if path == '/settings/earthRally-scores.json' then return savedScores end return sample end
function jsonWriteFile(_, data) savedScores = data; return true end
local routeVersion, destination, waypoints, rebasing = 0, nil, {}, false
beamngEarth_api = {
  version = function() return 1, 13 end, has = function() return true end,
  ready = function() return true end, inWorld = function() return true end,
  connected = function() return true end, rebasing = function() return rebasing end,
  pose = function() return { lat = pos.lat, lon = 0, speed = pos.speed, camera = false } end,
  toGame = function(lat, lon) return lon * M_PER_DEG, lat * M_PER_DEG, 0 end,
  toGeo = function(x, y) return y / M_PER_DEG, x / M_PER_DEG, 0 end,
  groundHeight = function() return 0 end,
  teleport = function() return true end,
  gpsRoute = function() return { points = { { 0, 0 }, { .01, 0 } } } end,
  gpsSetRoute = function(points)
    destination, waypoints = points[#points], {}
    for n = 1, #points - 1 do waypoints[n] = points[n] end
    return true
  end,
  gps = function() return destination and { lat = destination.lat, lon = destination.lon,
    routeVersion = routeVersion, waypoints = waypoints } end,
}
local rally = require('earthRally/main')
rally.onExtensionLoaded()
T.check(rally.status().customDriver == true, 'customDriver defaults to on')
rally.setCustomDriver(false)
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
routeVersion = 1
T.check(rally.status().state == 'ready' and rally.status().race == nil, 'normal flow has no race')

T.check(rally.race(), 'race starts at the stage start')
T.check(spawned.model == 'sunburst' and spawned.options.config == 'cfg' and spawned.options.autoEnterVehicle == false,
  'rival is the player\'s car and does not take control')
T.check(math.abs(spawned.options.pos.y) < 1 and math.abs(spawned.options.pos.x) > 2.5,
  'single rival spawns head-to-head beside the player on the starting grid')
T.check(rally.status().race.active and rally.status().state == 'countdown', 'race counts down')
rally.onUpdate(0.2, 3)
T.check(rally.status().countdown == 3, 'countdown waits until the rival is placed')
rally.onUpdate(1, 1)
T.check(actions[#actions][1] == 'rival' and actions[#actions][3] == true, 'rival is held after it settles')
rally.onUpdate(1, 1)
rally.onUpdate(3, 3)
T.check(rally.status().state == 'running' and actions[#actions][1] == 'rival' and actions[#actions][3] == false
  and actions[#actions - 1][1] == 'player' and actions[#actions - 1][3] == false, 'both cars are released at go')

pos.lat = 40 / M_PER_DEG
rivalPos = mapVec(0, 100, 0)
local queriesBeforeChain = queries
rally.onUpdate(1, 1)
local steerCmd = commands[#commands - 2]
local n2, n3 = 'N' .. (queriesBeforeChain + 2), 'N' .. (queriesBeforeChain + 3)
T.check(steerCmd and steerCmd:find('driveUsingPath', 1, true) and steerCmd:find('"' .. n2 .. '","' .. n3 .. '"', 1, true),
  'rival is sent a chain of road nodes ahead')
T.check(steerCmd and steerCmd:find("avoidCars='on'", 1, true), 'rival defaults to avoidCars on')
T.check(steerCmd and steerCmd:find('wpSpeeds={[wp[#wp]]=65.0}', 1, true) and steerCmd:find('ai.setRacing(true)', 1, true),
  'rival enables racing mode and sets safe curvature tail speed')
T.check(steerCmd and steerCmd:find("routeSpeedMode='limit', routeSpeed=200.00", 1, true),
  'unrestricted pace uses explicit limit mode with high ceiling')
T.check(steerCmd and steerCmd:find('turnForceCoef=2.20', 1, true)
  and steerCmd:find('staticFrictionCoefMult=1.10', 1, true)
  and steerCmd:find("setSpeedProfileMode('ForwBack')", 1, true),
  'racing-line AI skill params and ForwBack speed profile are active by default')
T.check(steerCmd and steerCmd:find('elseif true or', 1, true), 'initial steer forces path start')
T.check(rival.CHAIN_COUNT == 16 and (queries - queriesBeforeChain) == 17 and math.abs(map.nodes['N' .. queries].pos.y - (100 + 16 * rival.CHAIN_STEP_M)) < 2,
  'the chain spans the route ahead')
local prevQueries = queries
rivalPos = mapVec(0, 120, 0)
rally.onUpdate(1, 1)
T.check(queries == prevQueries, 'the chain is not re-queried while it is long enough')
T.check(commands[#commands]:find('elseif false or', 1, true), 'heartbeat checks AI mode without forcing a restart')
pos.lat = 0
rivalPos = mapVec(0, 50, 0)
rally.onUpdate(1, 1)
T.check(math.abs(rally.status().race.gap - 50) < 1, 'gap is measured along the route')

rally.onBeamNGEarthContentChanged({ kinds = { graph = true } })
rally.onUpdate(1, 1)
T.check(queries == prevQueries and commands[#commands]:find('elseif false or', 1, true),
  'navgraph update keeps the active chain when its tail node is still present')
local cmdsBeforeMap = #commands
rally.onVehicleMapmgrUpdate(ids.rival)
rally.onUpdate(0.05, 0.05)
T.check(#commands > cmdsBeforeMap, 'onVehicleMapmgrUpdate re-sends the path on the next frame')
local queriesBeforeStale = queries
rally.onRivalStalePath()
rally.onUpdate(0.05, 0.05)
T.check(queries > queriesBeforeStale and commands[#commands]:find('elseif true or', 1, true),
  'onRivalStalePath invalidates the chain and replans immediately')
map.nodes = {}
rally.onBeamNGEarthContentChanged({ kinds = { graph = true } })
rally.onUpdate(1, 1)
T.check(queries > queriesBeforeStale and commands[#commands]:find('elseif true or', 1, true),
  'navgraph reload invalidates the chain and replans when its tail node disappears')

rivalPos = mapVec(0, 115, 0)
pos.speed = 25
rally.onUpdate(0.5, 0.5)
T.check(not rally.status().race.holding and rally.status().race.speedCap ~= nil
  and commands[#commands]:find("setSpeedMode('limit')", 1, true),
  'rival smoothly caps speed when moderately ahead instead of stopping')

rivalPos = mapVec(0, 600, 0)
rally.onUpdate(1, 1)
T.check(rally.status().race.checkpoints == 1, 'rival crossing is counted')
T.check(rally.status().race.holding and commands[#commands]:find('stop', 1, true), 'rival waits when past the safety hold limit')

rebasing = true
rally.onUpdate(1, 0.1)
rebasing = false
rally.onBeamNGEarthRebased({ purpose = 'rebase' })

pos.lat, pos.speed = .0025, 100
rally.onUpdate(1, 1)
pos.lat = .0045
rally.onUpdate(1, 1)
pos.lat = .0051
rally.onUpdate(1, 1)
T.check(rally.status().nextCheckpoint == 2 and rally.status().race.delta and rally.status().race.delta > 0,
  'checkpoint shows the gap to the rival')

rivalPos = mapVec(0, 0, 0)
pos.lat = .0075
rally.onUpdate(1, 1)
T.check(placed and placed.y > .0075 * M_PER_DEG - 110 and placed.y < .0075 * M_PER_DEG - 70,
  'a rival left far behind is put back on the route ~90 m behind the player')

-- Verify groundHeight nil skips respawn, and 'land' kind triggers behind-respawn even under MAX_BEHIND_M.
local origGround = beamngEarth_api.groundHeight
placed = nil
beamngEarth_api.groundHeight = function() return nil end
rivalPos = mapVec(0, 0, 0)
rally.onUpdate(1, 1)
T.check(placed == nil, 'respawn is skipped when groundHeight is unavailable')
beamngEarth_api.groundHeight = function(_, y)
  if y < .0075 * M_PER_DEG - 150 then return 0, 'land' end
  return 0, 'terrain'
end
rivalPos = mapVec(0, .0075 * M_PER_DEG - 200, 0)
rally.onUpdate(1, 1)
T.check(placed ~= nil, 'rival off the collidable terrain block behind player respawns immediately')
beamngEarth_api.groundHeight = origGround

placed = nil
kicked = nil
local cmdsAfterRespawn = #commands
rivalPos = mapVec(0, .0075 * M_PER_DEG - 10, 0)
rally.onUpdate(0.4, 0.4)
T.check(kicked == nil and #commands == cmdsAfterRespawn,
  'no launch or AI command is sent while the respawn reset settles')
rally.onUpdate(0.6, 0.6)
T.check(kicked and math.abs(kicked.y - rival.RESPAWN_MAX_SPEED) < 1,
  'respawned rival launches along the route at capped speed after settling')
T.check(commands[cmdsAfterRespawn + 1] == 'mapmgr.requestMap()' and commands[#commands]:find('driveUsingPath', 1, true),
  'after respawn settles, rival refreshes the map and steers')
rivalUp = -1
for _ = 1, 3 do rally.onUpdate(1, 1) end
T.check(placed == nil, 'no respawn while the grace period runs')
for _ = 1, 8 do rally.onUpdate(1, 1) end
T.check(placed ~= nil, 'a flipped rival is put back on the route')
rivalUp = 1
rally.onUpdate(1, 1) -- finish respawn settle before aggression test

T.check(rally.setAggression(0.5) and rally.status().aggression == 0.5, 'aggression is tunable')
T.check(commands[#commands] == string.format('ai.setAggression(%.2f)', 0.5 + rival.AGG_STRAIGHT_BONUS), 'aggression applies to the running rival')
rally.setAggression(5)
T.check(rally.status().aggression == 2.0, 'aggression is clamped')
T.check(not rally.setAggression('x'), 'invalid aggression is rejected')
T.check(rally.status().avoidCars == true, 'avoidCars defaults to on')
T.check(rally.setAvoidCars(false) and rally.status().avoidCars == false, 'avoidCars is toggleable')
T.check(commands[#commands]:find("ai.setAvoidCars('off')", 1, true), 'avoidCars applies to the running rival')
T.check(not rally.setAvoidCars('yes'), 'invalid avoidCars is rejected')
rally.setAvoidCars(true)
T.check(rally.status().racing == true, 'race mode defaults to on')
T.check(rally.setRacing(false) and rally.status().racing == false, 'race mode is toggleable')
T.check(commands[#commands]:find('ai.setRacing(false)', 1, true), 'race mode applies to the running rival')
T.check(not rally.setRacing('no'), 'invalid race mode is rejected')
rally.setRacing(true)
T.check(rally.status().rubberBand == false, 'rubberBand defaults to off')
T.check(rally.setRubberBand(true) and rally.status().rubberBand == true, 'rubberBand is toggleable')
T.check(commands[#commands]:find("ai.setAggressionMode('rubberBand')", 1, true), 'rubberBand applies to the running rival')
T.check(not rally.setRubberBand('yes'), 'invalid rubberBand is rejected')
rally.setRubberBand(false)
T.check(rally.status().gripAssist == nil and rally.setGripAssist == nil, 'gripAssist is removed')
T.check(rally.status().aiParams == true, 'aiParams defaults to on')
T.check(rally.setAiParams(false) and rally.status().aiParams == false, 'aiParams is toggleable')
T.check(commands[#commands]:find('turnForceCoef=2', 1, true)
  and commands[#commands]:find('staticFrictionCoefMult=0.95', 1, true)
  and commands[#commands]:find('setSpeedProfileMode(nil)', 1, true),
  'disabling aiParams restores stock BeamNG defaults and clears speed profile mode')
T.check(rally.setAiParams(true) and commands[#commands]:find('turnForceCoef=2.20', 1, true)
  and commands[#commands]:find("setSpeedProfileMode('ForwBack')", 1, true), 'aiParams applies to the running rival')
T.check(not rally.setAiParams('yes'), 'invalid aiParams is rejected')
T.check(rally.status().pedalAssist == true, 'pedalAssist defaults to on')
T.check(rally.setPedalAssist(false) and rally.status().pedalAssist == false
  and commands[#commands]:find("extensions.unload('earthRallyAssist')", 1, true), 'pedalAssist unloads when toggled off')
T.check(rally.setPedalAssist(true) and rally.status().pedalAssist == true
  and commands[#commands]:find("extensions.load('earthRallyAssist')", 1, true), 'pedalAssist loads when toggled on')
T.check(not rally.setPedalAssist('yes'), 'invalid pedalAssist is rejected')

pos.lat = .0095
rally.onUpdate(1, 1)
pos.lat = .0102
rally.onUpdate(1, 1)
local status = rally.status()
T.check(status.state == 'finished' and not status.race.active and status.race.result:find('You won', 1, true),
  'finishing first wins the race')
T.check(deleted, 'rival is removed after the race')

pos.lat, pos.speed = 0, 0
T.check(rally.race(), 'race can be restarted')
rally.cancel()
T.check(deleted and rally.status().race == nil and actions[#actions][1] == 'player', 'cancel removes the rival')
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.start() and rally.status().race == nil, 'normal start has no rival')
rally.cancel()
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.race(), 'race starts before unload check')
rally.onExtensionUnloaded()
T.check(deleted and rally.status().race == nil, 'extension unload removes the rival')

-- Watch AI mode: attaches to player car, never deletes it on cancel/unload, exposes live params & presets.
local aitestLib = require('earthRally/aitest')
local at = aitestLib.new()
at.start('Test Stage', { model = 'vivace' }, { aggression = 1.0 })
at.tick(1.0, 1.0, 20, 20, 0.5, 2.0, { runway = 250, tailV = 35, src = 'getPath', replanSeq = 1 })
at.noteCrash()
local sum = at.finish('finished', 42.5, { [1] = 42.5 }, 500, 500)
T.check(sum and sum.crashes == 1 and sum.avgKmh == 72 and sum.getPathRate == 1, 'aitest records run summary')

local watchRival = rival.new()
local playerDeleted = false
local watchCmds = {}
local playerObj = {
  getID = function() return 77 end,
  delete = function() playerDeleted = true end,
  queueLuaCommand = function(_, c) watchCmds[#watchCmds + 1] = c end,
  getPosition = function() return vec3(0, 0, 10) end,
  getVelocity = function() return vec3(0, 0, 0) end,
  getDirectionVector = function() return vec3(0, 1, 0) end,
  getDirectionVectorUp = function() return vec3(0, 0, 1) end,
}
local prevGetObjectByID = _G.getObjectByID
_G.getObjectByID = function(id) return id == 77 and playerObj or nil end
local stageDummy = { name = 'Watch Stage', checkpoints = { { lat = 0.004, lon = 0, radius = 20 } } }
local trackDummy = rival.track({ { lat = 0, lon = 0 }, { lat = 0.004, lon = 0 } })
T.check(watchRival.attach(nil, playerObj, stageDummy, trackDummy), 'watch rival attaches to player car')
T.check(watchRival.isReady(), 'attached watch rival is immediately ready')
T.check(watchRival.setParam('turnForceCoef', 4.0), 'setParam updates turnForceCoef')
T.check(watchRival.setParam('aggStraightBonus', 0.6) and watchRival.aiConfig().aggStraightBonus == 0.6,
  'setParam updates aggStraightBonus')
T.check(watchRival.setParam('aggStraightBonus', 1.5) and watchRival.aiConfig().aggStraightBonus == 0.9,
  'aggStraightBonus clamps to 0.9')
T.check(watchRival.setParam('aggStraightBonus', 0.0) and watchRival.aiConfig().aggStraightBonus == 0.1,
  'aggStraightBonus clamps to 0.1')
T.check(math.abs(rival.scheduledAggression(1.0, 0, 0.7) - 1.7) < 1e-6,
  'scheduledAggression uses custom straightBonus on straights')
T.check(not watchRival.setParam('boostAccel', 1.5), 'setParam rejects removed boostAccel')
T.check(not watchRival.setParam('invalidKey', 1.0), 'setParam rejects unknown keys')
T.check(watchRival.setDebugDraw('trajectory'), 'setDebugDraw accepts trajectory')
T.check(not watchRival.setDebugDraw('bogus'), 'setDebugDraw rejects bogus mode')
T.check(watchRival.applyPreset('stock'), 'applyPreset stock succeeds')
T.check(watchRival.aiConfig().boostAccel == nil and watchRival.aiConfig().aiParams == false and watchRival.aiConfig().pedalAssist == false,
  'stock preset clears aiParams and pedalAssist')
T.check(watchRival.applyPreset('rally'), 'applyPreset rally succeeds')
T.check(watchRival.aiConfig().turnForceCoef == 2.2 and watchRival.aiConfig().aiParams == true and watchRival.aiConfig().pedalAssist == true,
  'rally preset sets rally defaults and enables pedalAssist')
T.check(not watchRival.applyPreset('grip'), 'removed grip preset is rejected')
T.check(watchRival.go(), 'watch rival go succeeds without unfreezing')
watchRival.despawn()
_G.getObjectByID = prevGetObjectByID
T.check(not playerDeleted, 'watch rival despawn NEVER deletes the player vehicle')
T.check(watchCmds[#watchCmds] and watchCmds[#watchCmds]:find("ai.setMode%('disabled'%)")
  and watchCmds[#watchCmds]:find("setSpeedProfileMode%(nil%)")
  and watchCmds[#watchCmds]:find("extensions%.unload%('earthRallyAssist'%)")
  and watchCmds[#watchCmds]:find("input%.event%('throttle', 0, 1%)"),
  'watch rival despawn disables AI, clears throttle, unloads pedal assist, and resets speed profile')

-- Roster opponent picker: PI matching, drag/police exclusion, distinct models, mirror fallback.
local roster = require('earthRally/roster')
local prevCV, prevPerf = _G.core_vehicles, _G.gameplay_vehiclePerformance
_G.core_vehicles = {
  getModelList = function()
    return {
      models = {
        { key = 'vivace', Type = 'Car', Name = 'Cherrier Vivace' },
        { key = 'sunburst', Type = 'Car', Name = 'Hirochi Sunburst' },
        { key = 'etk800', Type = 'Car', Name = 'ETK 800' },
        { key = 'us_semi', Type = 'Truck', Name = 'Gavril T-Series' },
      }
    }
  end,
  getModel = function(k)
    local map = {
      vivace = { model = { Name = 'Cherrier Vivace' }, configs = {
        { key = 'asphalt_SQ', Configuration = 'Rally', ['Config Type'] = 'Factory' },
      }},
      sunburst = { model = { Name = 'Hirochi Sunburst', paints = { Red = {} } }, configs = {
        { key = 'sport_RS', Configuration = 'Sport RS', ['Config Type'] = 'Factory', ['Performance Data'] = { brakingG = 1.05 } },
        { key = 'drag', Configuration = 'Drag', ['Config Type'] = 'Drag', ['Performance Data'] = { brakingG = 0.7 } },
        { key = 'police', Configuration = 'Police', ['Config Type'] = 'Police' },
      }},
      etk800 = { model = { Name = 'ETK 800', paints = { Silver = {} } }, configs = {
        { key = 'ttsport', Configuration = 'ttSport', ['Config Type'] = 'Factory', ['Performance Data'] = { brakingG = 1.02 } },
      }},
    }
    return map[k]
  end,
}
_G.gameplay_vehiclePerformance = {
  getClassFromVehId = function() return { class = { name = 'A' }, performanceIndex = 75 } end,
  getClassFromConfig = function(m, c)
    local pi = { ['vivace/asphalt_SQ'] = 75, ['sunburst/sport_RS'] = 74, ['sunburst/drag'] = 76, ['etk800/ttsport'] = 78 }
    local v = pi[m .. '/' .. c]
    return v and { class = { name = 'A' }, performanceIndex = v } or nil
  end,
}
local picked = roster.pick({ getID = function() return 77 end, JBeam = 'vivace', partConfig = 'vehicles/vivace/asphalt_SQ.pc' }, 2, 'match')
T.check(#picked.specs == 2, 'roster picks requested number of opponents')
T.check(picked.specs[1].model ~= picked.specs[2].model, 'roster picks distinct car models')
T.check(picked.specs[1].config ~= 'drag' and picked.specs[2].config ~= 'drag', 'roster excludes drag configs')
T.check(picked.specs[1].config ~= 'police' and picked.specs[2].config ~= 'police', 'roster excludes police configs')
local mirror = roster.pick({ getID = function() return 77 end, JBeam = 'vivace', partConfig = 'vehicles/vivace/asphalt_SQ.pc', color = '0.9 0.1 0.1 1' }, 3, 'mirror')
T.check(#mirror.specs == 3 and mirror.specs[1].model == 'vivace' and mirror.specs[3].model == 'vivace', 'mirror mode clones player model')
T.check(mirror.specs[1].paint and mirror.specs[2].paint and mirror.specs[3].paint, 'mirror mode assigns fallback metallic paints')
-- Distinct paint picker: avoids colors within RGB distance 0.12 and falls back to HSV metallic when exhausted
do
  local used = { { 0.90, 0.10, 0.10 } }
  local factoryPaints = {
    NearRed = { baseColor = { 0.88, 0.12, 0.12, 1 } },
    Blue = { baseColor = { 0.10, 0.25, 0.90, 1 } },
  }
  local pName, pTbl = roster.pickDistinctPaint(factoryPaints, used, 1)
  T.check(pName == 'Blue' and pTbl == nil and #used == 2, 'distinct paint skips factory color too close to player color')
  local pName2, pTbl2 = roster.pickDistinctPaint(factoryPaints, used, 2)
  T.check(pName2 == nil and type(pTbl2) == 'table' and type(pTbl2.baseColor) == 'table' and #used == 3,
    'distinct paint falls back to HSV-spaced metallic paint when factory colors are exhausted')
end
_G.core_vehicles, _G.gameplay_vehiclePerformance = prevCV, prevPerf

-- Online 450 m racing-line solver: Out-In-Out profile, corridor clamping, and toggle.
local rl = require('earthRally/raceline')
local cornerNodes, cornerIds = {}, {}
local function addN(id, x, y, r)
  cornerIds[#cornerIds + 1] = id
  cornerNodes[id] = { pos = vec3(x, y, 0), radius = r, links = {} }
end
for k = 0, 10 do addN('s' .. k, 0, k * 10, 3.85) end
for k = 1, 9 do
  local a = k * (math.pi / 2) / 9
  addN('c' .. k, 35 - 35 * math.cos(a), 100 + 35 * math.sin(a), 3.85)
end
for k = 1, 10 do addN('e' .. k, 35 + k * 10, 135, 3.85) end
for i = 1, #cornerIds - 1 do
  local u, v = cornerIds[i], cornerIds[i + 1]
  local e = { inNode = u, outNode = v, inRadius = 3.85, outRadius = 3.85 }
  cornerNodes[u].links[v] = e
  cornerNodes[v].links[u] = e
end
local solved = rl.solve(cornerIds, cornerNodes, { x = 0, y = 0, z = 0 }, { carWidth = 2.0, safetyMargin = 0.55 })
T.check(solved and solved.points and #solved.points >= 20, 'raceline produces resampled stations')
local minA, maxA = 0, 0
for _, p in ipairs(solved.points) do
  if p.alpha < minA then minA = p.alpha end
  if p.alpha > maxA then maxA = p.alpha end
end
T.check(minA < -0.5 and maxA > 1.5, 'raceline swings outside before turn-in and clips inside apex')
-- alpha is measured from the smoothed spline; the corridor applies to the true offset from the OSM polyline.
T.check(solved.maxOffset <= 2.31, 'raceline stays strictly within road corridor')
T.check(solved.maxOffset >= 2.2, 'raceline uses the full corridor width (exact solve, not stuck near center)')
-- Fast 90-degree sweeper (R = 150 m): long-wavelength out-in-out that iterative SOR from the centerline
-- never converged on (apex stayed near the center). The exact solve must reach the inside edge.
do
  local sw, swIds = {}, {}
  local function addS(id, x, y)
    swIds[#swIds + 1] = id
    sw[id] = { pos = vec3(x, y, 0), radius = 3.85, links = {} }
  end
  for k = 0, 10 do addS('a' .. k, 0, k * 10) end
  for k = 1, 24 do
    local a = k * (math.pi / 2) / 24
    addS('b' .. k, 150 - 150 * math.cos(a), 100 + 150 * math.sin(a))
  end
  for k = 1, 10 do addS('d' .. k, 150 + k * 10, 250) end
  for i = 1, #swIds - 1 do
    local u, v = swIds[i], swIds[i + 1]
    local e = { inNode = u, outNode = v, inRadius = 3.85, outRadius = 3.85 }
    sw[u].links[v] = e
    sw[v].links[u] = e
  end
  local swSol = rl.solve(swIds, sw, { x = 0, y = 0, z = 0 }, { carWidth = 2.0, safetyMargin = 0.55 })
  local apex = 0
  for _, p in ipairs(swSol and swSol.points or {}) do
    if p.alpha > apex then apex = p.alpha end
  end
  T.check(swSol and apex >= 1.9 and swSol.maxOffset >= 2.2 and swSol.maxOffset <= 2.31, 'fast sweeper apex reaches the inside edge')
end
T.check(rally.setRacingLine(true) and rally.status().racingLine == true, 'racingLine toggles on')
T.check(rally.setRacingLine(false) and rally.status().racingLine == false, 'racingLine toggles off')

-- Unified Start with rivalCount = 0 (Time Trial) vs > 0 (Race)
rally.cancel()
pos.lat, pos.speed = 0, 0
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
routeVersion = 1
T.check(rally.setRivalCount(0) and rally.status().rivalCount == 0, 'rivalCount accepts 0 (Time Trial)')
T.check(rally.start() and rally.status().race == nil and rally.status().state == 'countdown',
  'start() with rivalCount=0 runs solo Time Trial')
rally.cancel()
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
T.check(rally.setRivalCount(2) and rally.status().rivalCount == 2, 'rivalCount accepts 2')
T.check(rally.start() and rally.status().race and rally.status().race.active and rally.status().race.count == 2,
  'start() with rivalCount=2 launches a 2-rival race')
rally.cancel()
rally.setRivalCount(0)

-- Leading AI crash resets in-place on the road (standing start), not behind the player
rally.teleport()
rally.onBeamNGEarthTeleported()
rally.onUpdate(1, 1)
routeVersion = 1
T.check(rally.race(), 'race starts for leading-crash test')
rally.onUpdate(1, 1)
rally.onUpdate(3, 3)
pos.lat, pos.speed = .001, 20
rivalPos = mapVec(25, .001 * M_PER_DEG + 60, 0)
rivalSpeed, rivalUp = 0, 0
placed, kicked = nil, nil
rally.onUpdate(1, 6) -- clear grace
rally.onUpdate(1, 2) -- trigger flip reset while > 20 m ahead of player (inside 160 m bubble)
T.check(placed and placed.y > .001 * M_PER_DEG + 40 and math.abs(placed.x) < 1,
  'leading crashed rival resets onto the road at its current progress, not behind player')
rally.onUpdate(1, 1)
T.check(kicked == nil, 'leading crashed rival resets with standing start instead of flying kick')
-- Small lead (< 20 m) falls back to respawning behind player to avoid spawning on top of them
rivalPos = mapVec(5, .001 * M_PER_DEG + 5, 0)
placed, kicked = nil, nil
rally.onUpdate(1, 6)
rally.onUpdate(1, 2)
T.check(placed and placed.y < .001 * M_PER_DEG, 'crashed rival within 20 m of player respawns behind player')
rivalSpeed, rivalUp = 30, 1
rally.cancel()

print(string.format('earth rally rival: %d passed, %d failed', T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
