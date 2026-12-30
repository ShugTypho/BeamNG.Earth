local dir = arg[0]:match('^(.*)[/\\]') or '.'
package.path = dir .. '/../lua/ge/extensions/?.lua;' .. package.path

local T = { passed = 0, failed = 0 }
local function check(ok, label)
  if ok then
    T.passed = T.passed + 1
  else
    T.failed = T.failed + 1
    print('FAIL: ' .. label)
  end
end

local M_PER_DEG = 6371000 * math.pi / 180
local function v3(x, y, z) return { x = x, y = y, z = z or 0 } end
vec3 = v3
quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end

local rival = require('earthRally/rival')

-- 1. Public API & exact tuning constants surface
local expectedConstants = {
  CHAIN_STEP_M = 25, CHAIN_COUNT = 16, CHAIN_SPAN_M = 450, REPLAN_BELOW_M = 200,
  PACE_START_M = 80, PACE_FULL_M = 135, PACE_MAX_SPEED = 50, PACE_MIN_SPEED = 3, PACE_MIN_SCALE = 0.72,
  HOLD_AHEAD_M = 200, RESUME_AHEAD_M = 185, HOLD_AHEAD_SPEED = 13.89, EDGE_HOLD_M = 90, EDGE_RESUME_M = 120,
  MAX_BEHIND_M = 400, RESPAWN_BEHIND_M = 50, RESPAWN_MAX_SPEED = 25, RESPAWN_SPEED_SCALE = 0.25,
  REPOSITION_SPEED_SCALE = 0.85, FINISH_EXEMPT_M = 200, RB_AHEAD_DROP = 0.18,
  RB_BEHIND_START_M = 50, RB_BEHIND_FULL_M = 130, RB_BOOST_MAX = 4.0, PACK_STAGGER_M = 12,
  SPAWN_AHEAD_M = 8, SPAWN_LAT_M = 3.0, SETTLE_S = 1, RESPAWN_SETTLE_S = 0.5, DRIVE_INTERVAL_S = 1,
  SPEED_INTERVAL_S = 0.2, ROAD_REACH_M = 20, MIN_ROAD_DRIVABILITY = 0.5, NODE_REACH_M = 40,
  NODE_MIN_AHEAD_M = 15, UNLIMITED_SPEED = 200, TAIL_GRIP = 7.0, TAIL_SPEED_MIN = 12,
  TAIL_SPEED_MAX = 65, AGGRESSION = 1.0, AGGRESSION_MIN = 0.3, AGGRESSION_MAX = 2.0,
  AVOID_CARS = true, RACING = true, RUBBER_BAND = false, RACING_LINE = true,
  RL_RESERVE_M = 100, AGG_STRAIGHT_BONUS = 0.35, AGG_TIGHT_DROP = 0.00,
  AGG_KAPPA_FAST = 0.008, AGG_KAPPA_TIGHT = 0.022, DEBUG_LOG = false, DEBUG_DRAW = 'off',
  USE_AI_PARAMS = true, SPEED_PROFILE = 'ForwBack', PEDAL_ASSIST = true, CUSTOM_DRIVER = true,
  TURN_FORCE = 2.2, EDGE_DIST = 0.0, AWARENESS_FORCE = 0.25, LOOK_AHEAD_KV = 0.60,
  FRICTION_MULT = 1.10, GRACE_S = 6, STUCK_SPEED = 2, STUCK_S = 2, FLIP_UP = 0.35, FLIP_S = 1.5,
}
for k, v in pairs(expectedConstants) do
  check(rival[k] == v, 'constant ' .. k .. ' matches baseline')
end

local expectedExports = {
  'track', 'progress', 'pointAt', 'direction', 'paceSpeed', 'tailSpeed',
  'curvatureAhead', 'scheduledAggression', 'dynamicAwareness', 'new',
}
for _, fn in ipairs(expectedExports) do
  check(type(rival[fn]) == 'function', 'module export ' .. fn .. ' exists')
end

local probeInst = rival.new()
local expectedMethods = {
  'spawn', 'attach', 'isReady', 'revForLaunch', 'update', 'go',
  'setAggression', 'setAvoidCars', 'setRacing', 'setRubberBand', 'setAiParams',
  'setPedalAssist', 'setCustomDriver', 'setRacingLine', 'setParam', 'setDebugDraw',
  'applyPreset', 'aiConfig', 'setTelemetry', 'onDriverTelemetry', 'track', 'telemetry',
  'copySettingsFrom', 'onMapUpdate', 'requestReplan', 'onRebasing', 'rebased',
  'graphChanged', 'despawn', 'status',
}
for _, fn in ipairs(expectedMethods) do
  check(type(probeInst[fn]) == 'function', 'instance method ' .. fn .. ' exists')
end

-- Shared mock harness helpers
local function makeApi(opts)
  opts = opts or {}
  local isRebasing = false
  return {
    rebasing = function() return isRebasing end,
    setRebasing = function(v) isRebasing = v end,
    toGame = function(lat, lon) return lon * M_PER_DEG, lat * M_PER_DEG, 0 end,
    toGeo = function(x, y) return y / M_PER_DEG, x / M_PER_DEG, 0 end,
    groundHeight = opts.groundHeight or function() return 0, 'terrain' end,
  }
end

local function makeVeh(id, startY, opts)
  opts = opts or {}
  local state = {
    pos = v3(0, startY or 0, 0),
    vel = v3(0, opts.speed or 20, 0),
    dir = v3(0, 1, 0),
    up = v3(0, 0, 1),
    cmds = {},
    events = {},
    deleted = false,
  }
  local obj = {
    JBeam = 'sunburst',
    partConfig = 'cfg',
    getID = function() return id end,
    getPosition = function() return state.pos end,
    getVelocity = function() return state.vel end,
    getDirectionVector = function() return state.dir end,
    getDirectionVectorUp = function() return state.up end,
    getInitialWidth = function() return 1.9 end,
    queueLuaCommand = function(_, text)
      state.cmds[#state.cmds + 1] = text
      state.events[#state.events + 1] = 'cmd'
    end,
    applyClusterVelocityScaleAdd = function(_, _, _, vx, vy)
      state.kick = { x = vx, y = vy }
      state.events[#state.events + 1] = 'kick'
    end,
    delete = function()
      state.deleted = true
      state.events[#state.events + 1] = 'delete'
    end,
  }
  return obj, state
end

-- Build a straight north-bound linked road graph from y=0 to y=maxY every stepY meters.
local function makeStraightGraph(maxY, stepY, withGetPath, extraNodesFn)
  local nodes, order = {}, {}
  for y = 0, maxY, stepY do
    local nid = 'n_' .. y
    order[#order + 1] = nid
    nodes[nid] = { pos = v3(0, y, 0), radius = 4.0, links = {} }
  end
  for i = 1, #order - 1 do
    local u, v = order[i], order[i + 1]
    local e = { inNode = u, outNode = v, drivability = 1.0, inRadius = 4.0, outRadius = 4.0 }
    nodes[u].links[v] = e
    nodes[v].links[u] = e
  end
  if extraNodesFn then extraNodesFn(nodes, order) end
  local mp = {
    objects = {},
    getMap = function() return { nodes = nodes } end,
    findClosestRoad = function(p)
      local best1, best2, d1, d2
      for id, n in pairs(nodes) do
        local d = math.sqrt((n.pos.x - p.x) ^ 2 + (n.pos.y - p.y) ^ 2)
        if not d1 or d < d1 then
          best2, d2 = best1, d1
          best1, d1 = id, d
        elseif not d2 or d < d2 then
          best2, d2 = id, d
        end
      end
      return best1, best2, d1
    end,
  }
  if withGetPath then
    mp.getPath = function(startId, targetId)
      local i1, i2
      for i, id in ipairs(order) do
        if id == startId then i1 = i end
        if id == targetId then i2 = i end
      end
      if not (i1 and i2 and i2 > i1) then return nil end
      local path = {}
      for i = i1, i2 do path[#path + 1] = order[i] end
      return path
    end
  end
  return mp, nodes, order
end

local function findCmd(cmds, needle, fromIdx)
  for i = fromIdx or 1, #cmds do
    if cmds[i]:find(needle, 1, true) then return cmds[i], i end
  end
  return nil, nil
end

local stage = {
  name = 'CharStage',
  checkpoints = { { lat = 0.005, lon = 0, radius = 20 }, { lat = 0.01, lon = 0, radius = 20 } },
}
local trk = rival.track({ { 0, 0 }, { 0.01, 0 } })

-- 2. Pathfinder tiers: getPath (+ 250m finish extension) and walkGraph fallback
do
  local api = makeApi()
  local veh, vst = makeVeh(101, 800, { speed = 25 })
  _G.getObjectByID = function(id) return id == 101 and veh or nil end
  _G.map = makeStraightGraph(1500, 25, true)
  local r = rival.new()
  r.setCustomDriver(false)
  check(r.attach(api, veh, stage, trk), 'getPath test attaches')
  check(r.go(), 'getPath test goes')
  r.update(api, 1.0, 1.0, { lat = 800 / M_PER_DEG, lon = 0, speed = 25 }, 0)
  local tel = r.telemetry()
  check(tel.diag and tel.diag.src == 'getPath', 'pathGraph (Dijkstra) is preferred when map.getPath exists')
  local driveCmd = findCmd(vst.cmds, 'driveUsingPath')
  check(driveCmd ~= nil and driveCmd:find('"n_1350"', 1, true) ~= nil,
    'pathGraph extends ~250 m past finish line along continuing road edges')
  r.despawn()
end

do
  local api = makeApi()
  local veh, vst = makeVeh(102, 50, { speed = 20 })
  _G.getObjectByID = function(id) return id == 102 and veh or nil end
  _G.map = makeStraightGraph(600, 25, false) -- no getPath -> walkGraph
  local r = rival.new()
  r.setCustomDriver(false)
  r.attach(api, veh, stage, trk)
  r.go()
  r.update(api, 1.0, 1.0, { lat = 50 / M_PER_DEG, lon = 0, speed = 20 }, 0)
  local tel = r.telemetry()
  check(tel.diag and tel.diag.src == 'walk', 'walkGraph fallback is used when map.getPath is unavailable')
  check(findCmd(vst.cmds, 'driveUsingPath') ~= nil, 'walkGraph emits driveUsingPath')
  r.despawn()
end

-- 3. Custom AI: setPath 6-float stride, heartbeat, setObstacles, telemetry trace, empty-chain stop, map/graph no-op
do
  local api = makeApi()
  local veh, vst = makeVeh(103, 50, { speed = 20 })
  local otherVeh = makeVeh(203, 80, { speed = 15 })
  _G.getObjectByID = function(id)
    if id == 103 then return veh end
    if id == 203 then return otherVeh end
  end
  local mp = makeStraightGraph(700, 25, true)
  mp.objects[103] = { damage = 42 }
  _G.map = mp
  local r = rival.new()
  r.setCustomDriver(true)
  r.attach(api, veh, stage, trk)
  r.setTelemetry(true)
  r.go()
  local nearby = { { id = 203, lat = 80 / M_PER_DEG, lon = 0 } }
  r.update(api, 1.0, 1.0, { lat = 50 / M_PER_DEG, lon = 0, speed = 20 }, 0, nearby)
  local setPathCmd = findCmd(vst.cmds, 'earthRallyDriver.setPath({')
  check(setPathCmd ~= nil, 'customDriver sends earthRallyDriver.setPath')
  check(setPathCmd and setPathCmd:find('earthRallyDriver.setActive(true)', 1, true) ~= nil,
    'customDriver activates driver on replan')
  local obsCmd = findCmd(vst.cmds, 'earthRallyDriver.setObstacles({')
  check(obsCmd ~= nil and obsCmd:find('0.00,80.00,0.00,15.00', 1, true) ~= nil,
    'customDriver pushes nearby obstacle positions and velocities')
  local tel = r.telemetry()
  check(tel.trace ~= nil and tel.trace.seq == 1 and #tel.trace.line >= 2 and tel.dmg == 42,
    'customDriver records replan trace and damage when telemetry is active')
  r.onDriverTelemetry(103, { dmg = 77, throttle = 0.8 })
  check(r.telemetry().dmg == 77 and r.telemetry().driver.throttle == 0.8,
    'onDriverTelemetry updates driver state and damage')

  -- Heartbeat on next tick (still plenty of runway)
  local beforeHb = #vst.cmds
  vst.pos = v3(0, 70, 0)
  r.update(api, 1.0, 1.0, { lat = 70 / M_PER_DEG, lon = 0, speed = 20 }, 1.0, {})
  check(findCmd(vst.cmds, 'earthRallyDriver.heartbeat()', beforeHb + 1) ~= nil,
    'customDriver sends heartbeat when no replan is needed')
  check(findCmd(vst.cmds, 'earthRallyDriver.setObstacles(nil)', beforeHb + 1) ~= nil,
    'customDriver clears obstacles when nearby list is empty')

  -- onMapUpdate increments mapSwaps without forcing replan; graphChanged is a no-op
  local prevSeq = r.telemetry().diag.replanSeq
  r.onMapUpdate(103)
  r.graphChanged()
  r.update(api, 0.1, 0.1, { lat = 70 / M_PER_DEG, lon = 0, speed = 20 }, 1.1, {})
  check(r.telemetry().diag.replanSeq == prevSeq, 'customDriver ignores non-rebase map/graph updates')

  -- Rebase clears state and disables customDriver
  local beforeReb = #vst.cmds
  r.onRebasing()
  check(findCmd(vst.cmds, 'earthRallyDriver.setObstacles(nil); earthRallyDriver.setActive(false)', beforeReb + 1) ~= nil,
    'onRebasing disables customDriver and clears obstacles')
  r.rebased()

  -- Empty chain stops customDriver after 3 consecutive failures
  _G.map = { getMap = function() return { nodes = {} } end, findClosestRoad = function() return nil end }
  local beforeEmpty = #vst.cmds
  r.update(api, 1.0, 1.0, { lat = 70 / M_PER_DEG, lon = 0, speed = 20 }, 2.0)
  r.update(api, 1.0, 1.0, { lat = 70 / M_PER_DEG, lon = 0, speed = 20 }, 3.0)
  check(findCmd(vst.cmds, "ai.setMode('stop')", beforeEmpty + 1) == nil,
    'customDriver tolerates 2 empty-chain attempts without stopping')
  r.update(api, 1.0, 1.0, { lat = 70 / M_PER_DEG, lon = 0, speed = 20 }, 4.0)
  check(findCmd(vst.cmds, "ai.setMode('stop')", beforeEmpty + 1) ~= nil,
    'customDriver stops on 3rd consecutive empty-chain attempt')
  r.despawn()
end

-- 4. Custom AI and racingLine are strictly coupled (on together, off together for Stock AI)
do
  local api = makeApi()
  local veh, vst = makeVeh(104, 50, { speed = 20 })
  _G.getObjectByID = function(id) return id == 104 and veh or nil end
  _G.map = makeStraightGraph(900, 25, true)
  local r = rival.new()
  check(r.status().customDriver == true and r.status().racingLine == true, 'customDriver and racingLine default ON together')
  r.attach(api, veh, stage, trk)
  r.go()
  r.setCustomDriver(false)
  check(r.status().customDriver == false and r.status().racingLine == false,
    'disabling customDriver disables racingLine for Stock AI')
  local offCmd = findCmd(vst.cmds, '_earthRallyRLHold=false')
  check(offCmd ~= nil and offCmd:find('turnForceCoef=2.20', 1, true) ~= nil,
    'disabling customDriver releases RL hold and restores turnForceCoef')
  r.setCustomDriver(true)
  check(r.status().customDriver == true and r.status().racingLine == true,
    'enabling customDriver enables racingLine together')
  r.setRacingLine(false)
  check(r.status().customDriver == false and r.status().racingLine == false,
    'disabling racingLine disables customDriver together')
  r.despawn()
end

-- 5. Stale-path cooldown rate limiting (0.5 s)
do
  local api = makeApi()
  local veh, vst = makeVeh(105, 50, { speed = 20 })
  _G.getObjectByID = function(id) return id == 105 and veh or nil end
  _G.map = makeStraightGraph(700, 25, true)
  local r = rival.new()
  r.attach(api, veh, stage, trk)
  r.go()
  r.update(api, 1.0, 1.0, { lat = 50 / M_PER_DEG, lon = 0, speed = 20 }, 0)
  local seq1 = r.telemetry().diag.replanSeq
  r.requestReplan(105)
  r.update(api, 0.05, 0.05, { lat = 50 / M_PER_DEG, lon = 0, speed = 20 }, 0.05)
  local seq2 = r.telemetry().diag.replanSeq
  check(seq2 == seq1 + 1, 'first requestReplan forces immediate replan')
  -- Second request within 0.5 s cooldown is ignored
  r.requestReplan(105)
  r.update(api, 0.1, 0.1, { lat = 50 / M_PER_DEG, lon = 0, speed = 20 }, 0.15)
  check(r.telemetry().diag.replanSeq == seq2, 'second requestReplan within 0.5s cooldown is rate-limited')
  r.despawn()
end

-- 6. Cleanup & VM boundary order: owned vs attached Watch AI despawn, plus revForLaunch once-only
do
  local api = makeApi()
  local playerVeh = makeVeh(10, 0, { speed = 0 })
  local rivalVeh, rst = makeVeh(106, 8, { speed = 0 })
  local freezeCalls = {}
  _G.core_vehicles = { spawnNewVehicle = function() return rivalVeh end }
  _G.core_vehicleBridge = { executeAction = function(v, act, val) freezeCalls[#freezeCalls + 1] = { v:getID(), act, val } end }
  _G.getObjectByID = function(id) return id == 106 and rivalVeh or (id == 10 and playerVeh or nil) end
  local r = rival.new()
  check(r.spawn(api, playerVeh, stage, trk, { lat = 0, lon = 0 }), 'owned rival spawns')
  r.update(api, 1.0, 1.0, { lat = 0, lon = 0, speed = 0 }, 0)
  check(r.isReady() and #freezeCalls == 1 and freezeCalls[1][2] == 'setFreeze' and freezeCalls[1][3] == true,
    'owned rival freezes via core_vehicleBridge after SETTLE_S')
  local beforeRev = #rst.cmds
  r.revForLaunch()
  r.revForLaunch()
  check(#rst.cmds == beforeRev + 1 and rst.cmds[#rst.cmds]:find("input.event('throttle'", 1, true) ~= nil,
    'revForLaunch executes exactly once while held')

  rst.events = {}
  rst.cmds = {}
  r.despawn()
  check(rst.deleted == true and rst.events[1] == 'cmd' and rst.events[2] == 'delete',
    'owned despawn queues cleanup command strictly BEFORE deleting vehicle')
  check(rst.cmds[1]:find("input.event('throttle', 0, 1)", 1, true) ~= nil
    and rst.cmds[1]:find("extensions.unload('earthRallyDriver')", 1, true) ~= nil
    and rst.cmds[1]:find("extensions.unload('earthRallyAssist')", 1, true) ~= nil,
    'owned despawn clears throttle and unloads driver and assist')
end

do
  local api = makeApi()
  local watchVeh, wst = makeVeh(107, 0, { speed = 0 })
  _G.getObjectByID = function(id) return id == 107 and watchVeh or nil end
  local r = rival.new()
  r.attach(api, watchVeh, stage, trk)
  r.despawn()
  check(wst.deleted == false, 'attached Watch AI despawn never deletes vehicle')
  local c = wst.cmds[#wst.cmds] or ''
  check(c:find("ai.setMode('disabled')", 1, true) ~= nil
    and c:find("setSpeedProfileMode(nil)", 1, true) ~= nil
    and c:find("extensions.unload('earthRallyDriver')", 1, true) ~= nil
    and c:find("extensions.unload('earthRallyAssist')", 1, true) ~= nil
    and c:find("debugMode='off'", 1, true) ~= nil
    and c:find("mapmgr.setMap=_earthRallyOrigSetMap", 1, true) ~= nil,
    'attached Watch AI despawn restores AI mode, speed profile, extensions, debug draw, and mapmgr')
end

-- 7. Custom AI respawn launchAtTargetSpeed (in-place vs behind-player capped)
do
  local api = makeApi()
  local playerVeh = makeVeh(11, 200, { speed = 15 })
  local rivalVeh, rst = makeVeh(108, 300, { speed = 0 })
  rst.up = v3(0, 0, -1) -- flipped
  _G.core_vehicles = { spawnNewVehicle = function() return rivalVeh end }
  _G.core_vehicleBridge = { executeAction = function() end }
  _G.spawn = { safeTeleport = function(_, p) rst.pos = v3(p.x, p.y, p.z); return true end }
  _G.getObjectByID = function(id) return id == 108 and rivalVeh or (id == 11 and playerVeh or nil) end
  _G.map = makeStraightGraph(900, 25, true)

  local r = rival.new()
  r.setCustomDriver(true)
  r.spawn(api, playerVeh, stage, trk, { lat = 200 / M_PER_DEG, lon = 0 })
  r.update(api, 1.0, 1.0, { lat = 200 / M_PER_DEG, lon = 0, speed = 15 }, 0)
  r.go()
  -- Clear grace (6s) then trigger flip (1.5s) while 100m ahead of player -> in-place reset
  r.update(api, 0.1, 6.0, { lat = 200 / M_PER_DEG, lon = 0, speed = 15 }, 6.0)
  r.update(api, 0.1, 2.0, { lat = 200 / M_PER_DEG, lon = 0, speed = 15 }, 8.0)
  rst.up = v3(0, 0, 1)
  local beforeSettle = #rst.cmds
  r.update(api, 0.6, 0.6, { lat = 200 / M_PER_DEG, lon = 0, speed = 15 }, 8.6)
  local launchCmd = findCmd(rst.cmds, 'earthRallyDriver.launchAtTargetSpeed(0.25)', beforeSettle + 1)
  check(launchCmd ~= nil, 'customDriver leading crash respawn queues conservative launchAtTargetSpeed(0.25)')

  -- Now fall far behind player -> clean behind-bubble reposition launches at own raceline speed (0.85, uncapped by playerSpeed)
  rst.pos = v3(0, 0, 0)
  r.update(api, 0.1, 0.1, { lat = 500 / M_PER_DEG, lon = 0, speed = 15 }, 9.0)
  local beforeSettle2 = #rst.cmds
  r.update(api, 0.6, 0.6, { lat = 500 / M_PER_DEG, lon = 0, speed = 15 }, 9.6)
  local cappedCmd = findCmd(rst.cmds, 'earthRallyDriver.launchAtTargetSpeed(0.85)', beforeSettle2 + 1)
  check(cappedCmd ~= nil, 'customDriver behind-bubble reposition launches at own raceline speed (0.85)')

  -- Proximity rubberband live aggression + proportional paceScale + behind catch-up boostAccel for Custom AI:
  r.setAggression(0.80)
  rst.pos = v3(0, 335, 0) -- +135 m ahead of player at 200 m -> skill eases to 0.62, paceScale drops to 0.720, boostAccel=0.00
  local beforeAhead = #rst.cmds
  r.update(api, 0.25, 0.25, { lat = 200 / M_PER_DEG, lon = 0, speed = 25 }, 10.0)
  check(findCmd(rst.cmds, 'aggression=0.62', beforeAhead + 1) ~= nil, 'customDriver eases aggression down to 0.62 when 135 m ahead')
  check(findCmd(rst.cmds, 'paceScale=0.720, boostAccel=0.00, speedCap=200.00', beforeAhead + 1) ~= nil,
    'customDriver scales planned speed via paceScale=0.720 instead of flat playerSpeed cap')
  rst.pos = v3(0, 70, 0) -- -130 m behind player at 200 m
  local beforeBehind = #rst.cmds
  r.update(api, 0.25, 0.25, { lat = 200 / M_PER_DEG, lon = 0, speed = 25 }, 10.3)
  check(findCmd(rst.cmds, 'aggression=1.00', beforeBehind + 1) ~= nil, 'customDriver boosts aggression up to 1.00 when 130 m behind')
  check(findCmd(rst.cmds, 'paceScale=1.000, boostAccel=3.04', beforeBehind + 1) ~= nil,
    'customDriver restores paceScale=1.000 and enables catch-up boostAccel when >50 m behind player')
  rst.pos = v3(0, 950, 0) -- 162 m from finish (< FINISH_EXEMPT_M=200), +170 m ahead of player at 780 m -> exempt from hold & ease-off
  local beforeFin = #rst.cmds
  r.update(api, 0.25, 0.25, { lat = 780 / M_PER_DEG, lon = 0, speed = 25 }, 10.6)
  check(not r.status().holding and r.status().speedCap == nil and findCmd(rst.cmds, 'aggression=0.80', beforeFin + 1) ~= nil,
    'customDriver is exempt from ahead hold, speedCap, and skill ease-off within 200 m of finish')

  -- Ahead hold (> HOLD_AHEAD_M=200, loaded terrain) cruises on-road at 50 km/h (speedCap=13.89), never full stop or setActive(false),
  -- and restores speedCap=200.00 quickly on resume (<= RESUME_AHEAD_M=185).
  rst.pos = v3(0, 410, 0) -- +210 m ahead of player at 200 m
  local beforeHold = #rst.cmds
  r.update(api, 0.25, 0.25, { lat = 200 / M_PER_DEG, lon = 0, speed = 25 }, 11.0)
  check(r.status().holding and findCmd(rst.cmds, 'speedCap=13.89', beforeHold + 1) ~= nil
    and findCmd(rst.cmds, 'setActive(false)', beforeHold + 1) == nil,
    'customDriver ahead hold cruises on-road at 50 km/h (speedCap=13.89) without disabling steering')
  local beforeResume = #rst.cmds
  r.update(api, 0.25, 0.25, { lat = 230 / M_PER_DEG, lon = 0, speed = 25 }, 11.3) -- gap=180 <= RESUME_AHEAD_M=185
  check(not r.status().holding and findCmd(rst.cmds, 'speedCap=200.00', beforeResume + 1) ~= nil,
    'customDriver resume from ahead hold restores speedCap=200.00')
  r.despawn()

  -- 2-by-X starting grid with player always last: slot 1 head-to-head left, slot 2 ahead of player, slot 3 ahead of slot 1, slot 4 row 2.
  local gridPos = {}
  _G.core_vehicles = { spawnNewVehicle = function(_, opts) gridPos[#gridPos + 1] = opts.pos; return rivalVeh end }
  local pGrid = makeVeh(11, 200, { speed = 0 })
  for slot = 1, 4 do
    local rg = rival.new()
    rg.spawn(api, pGrid, stage, trk, { lat = 200 / M_PER_DEG, lon = 0 }, { slot = slot, packSize = 4 })
    rg.despawn()
  end
  check(math.abs(gridPos[1].y - 200) < 0.5 and math.abs(gridPos[1].x + 3.0) < 0.2, 'grid slot 1 spawns head-to-head beside player (row 0, left)')
  check(math.abs(gridPos[2].y - 208) < 0.5 and math.abs(gridPos[2].x) < 0.2, 'grid slot 2 spawns in row 1 ahead of player')
  check(math.abs(gridPos[3].y - 208) < 0.5 and math.abs(gridPos[3].x + 3.0) < 0.2, 'grid slot 3 spawns in row 1 beside slot 2')
  check(math.abs(gridPos[4].y - 216) < 0.5 and math.abs(gridPos[4].x) < 0.2, 'grid slot 4 spawns in row 2 ahead of slot 2')
end

-- 8. copySettingsFrom & setParam re-enabling aiParams
do
  local a = rival.new()
  a.setAggression(1.4)
  a.setAvoidCars(false)
  a.setRacing(false)
  a.setRubberBand(true)
  a.setAiParams(false)
  a.setParam('turnForceCoef', 3.1) -- must re-enable aiParams
  check(a.aiConfig().aiParams == true and a.aiConfig().turnForceCoef == 3.1,
    'setParam on AI param re-enables aiParams')
  a.setPedalAssist(false)
  a.setCustomDriver(true)
  a.setParam('lineMargin', 0.8)
  a.setParam('aggStraightBonus', 0.5)
  a.setDebugDraw('speeds')

  local b = rival.new()
  b.copySettingsFrom(a)
  local ca, cb = a.aiConfig(), b.aiConfig()
  for k, v in pairs(ca) do
    check(cb[k] == v, 'copySettingsFrom copies ' .. k)
  end
end

print(string.format('earth rally rival characterization: %d passed, %d failed', T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
