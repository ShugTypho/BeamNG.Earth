local M = {}
local stages = require('earthRally/stages')
local raceline = require('earthRally/raceline')
local trackMod = require('earthRally/rival/track')
local cmdMod = require('earthRally/rival/commands')
local pathMod = require('earthRally/rival/pathfinder')
local steerMod = require('earthRally/rival/steering')
local configMod = require('earthRally/rival/config')
local recoveryMod = require('earthRally/rival/recovery')

M.CHAIN_STEP_M = 25
M.CHAIN_COUNT = 16
M.CHAIN_SPAN_M = 450
M.REPLAN_BELOW_M = 200
M.PACE_START_M = 80
M.PACE_FULL_M = 135
M.PACE_MAX_SPEED = 50
M.PACE_MIN_SPEED = 3
M.PACE_MIN_SCALE = 0.72
M.HOLD_AHEAD_M = 200
M.RESUME_AHEAD_M = 185
M.HOLD_AHEAD_SPEED = 13.89 -- 50 km/h rolling hold when ahead on loaded terrain
M.EDGE_HOLD_M = 90
M.EDGE_RESUME_M = 120
M.MAX_BEHIND_M = 400
M.RESPAWN_BEHIND_M = 50
M.RESPAWN_MAX_SPEED = 25
M.RESPAWN_SPEED_SCALE = 0.25
M.REPOSITION_SPEED_SCALE = 0.85
M.FINISH_EXEMPT_M = 200
M.RB_AHEAD_DROP = 0.18
M.RB_BEHIND_START_M = 50
M.RB_BEHIND_FULL_M = 130
M.RB_BOOST_MAX = 4.0
M.PACK_STAGGER_M = 12
M.SPAWN_AHEAD_M = 8
M.SPAWN_LAT_M = 3.0
M.SETTLE_S = 1
M.RESPAWN_SETTLE_S = 0.5
M.DRIVE_INTERVAL_S = 1
M.SPEED_INTERVAL_S = 0.2
M.ROAD_REACH_M = 20
M.MIN_ROAD_DRIVABILITY = 0.5
M.NODE_REACH_M = 40
M.NODE_MIN_AHEAD_M = 15
M.UNLIMITED_SPEED = 200
M.TAIL_GRIP = 7.0
M.TAIL_SPEED_MIN = 12
M.TAIL_SPEED_MAX = 65
M.AGGRESSION = 1.0
M.AGGRESSION_MIN = 0.3
M.AGGRESSION_MAX = 2.0
M.AVOID_CARS = true
M.RACING = true
M.RUBBER_BAND = false
M.RACING_LINE = true
M.LINE_MARGIN = raceline.DEFAULT_MARGIN
-- Receding horizon: keep a fixed lookahead reserve at the far end of the ~400 m streamed window so the
-- free far boundary only shapes the near line and is re-solved once more road streams in.
M.RL_RESERVE_M = 100
-- Dynamic curvature-scheduled aggression: push harder on straights/fast sweepers where static 1.0 is
-- timid, and back off slightly before tight corners so the AI never overshoots off-road.
M.AGG_STRAIGHT_BONUS = 0.35
M.AGG_TIGHT_DROP = 0.00
M.AGG_KAPPA_FAST = 0.008   -- R >= 125 m: full straight/sweeper bonus
M.AGG_KAPPA_TIGHT = 0.022  -- R <= 45 m: floor at base aggression (1.00)
M.DEBUG_LOG = false
M.DEBUG_DRAW = 'off'
M.USE_AI_PARAMS = true
M.SPEED_PROFILE = 'ForwBack'
M.PEDAL_ASSIST = true
M.CUSTOM_DRIVER = true
M.TURN_FORCE = 2.2
M.EDGE_DIST = 0.0
M.AWARENESS_FORCE = 0.25
M.LOOK_AHEAD_KV = 0.60
M.FRICTION_MULT = 1.10
M.GRACE_S = 6
M.STUCK_SPEED = 2
M.STUCK_S = 2
M.FLIP_UP = 0.35
M.FLIP_S = 1.5

M.track = trackMod.track
M.progress = trackMod.progress
M.progressInRange = trackMod.progressInRange
M.pointAt = trackMod.pointAt
M.direction = trackMod.direction
M.curvatureAhead = trackMod.curvatureAhead

function M.paceSpeed(gapVal, playerSpeed, slot)
  return trackMod.paceSpeed(M, gapVal, playerSpeed, slot)
end

function M.paceScale(gapVal, slot, nearFinish)
  return trackMod.paceScale(M, gapVal, slot, nearFinish)
end

function M.rubberBandSkill(baseSkill, gapVal, slot, nearFinish)
  return trackMod.rubberBandSkill(M, baseSkill, gapVal, slot, nearFinish)
end

function M.tailSpeed(track, s)
  return trackMod.tailSpeed(M, track, s)
end

function M.scheduledAggression(baseAgg, maxKappa, straightBonus)
  return trackMod.scheduledAggression(M, baseAgg, maxKappa, straightBonus)
end

function M.dynamicAwareness(baseAware, speed, sideState)
  return trackMod.dynamicAwareness(M, baseAware, speed, sideState)
end

function M.new()
  local self = {}
  local st = {
    ext = {},
    aggression = M.AGGRESSION,
    avoidCars = M.AVOID_CARS,
    racing = M.RACING,
    rubberBand = M.RUBBER_BAND,
    aiParams = M.USE_AI_PARAMS,
    pedalAssist = M.PEDAL_ASSIST,
    customDriver = M.CUSTOM_DRIVER,
    racingLine = M.RACING_LINE,
    lineMargin = M.LINE_MARGIN,
    aggStraightBonus = M.AGG_STRAIGHT_BONUS,
    debugDraw = M.DEBUG_DRAW,
    params = {
      turnForceCoef = M.TURN_FORCE,
      edgeDist = M.EDGE_DIST,
      awarenessForceCoef = M.AWARENESS_FORCE,
      lookAheadKv = M.LOOK_AHEAD_KV,
      staticFrictionCoefMult = M.FRICTION_MULT,
    },
  }

  local function reset()
    st.id, st.state, st.age, st.track, st.cps, st.cpS, st.owned = nil, 'none', 0, nil, nil, nil, true
    st.label, st.className, st.pi, st.aggressionOffset, st.driveOffset = nil, nil, nil, 0, 0
    st.nextCp, st.prev, st.splits, st.finishTime, st.gap = 1, nil, {}, nil, nil
    st.hint, st.playerHint, st.driveTimer, st.speedTimer, st.respawnWait, st.staleCooldown = nil, nil, 0, 0, 0, 0
    st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil
    st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, false
    st.lastSpeedCap, st.lastPaceScale, st.lastBoostAccel, st.lastSentAgg, st.lastSentAware, st.launchRevved = nil, nil, nil, nil, nil, false
    st.lastGeo, st.wasRebasing, st.holding, st.assisted, st.logging = nil, false, false, false, false
    st.grace, st.stuckT, st.flipT, st.kick = 0, 0, 0, nil
    st.crashes, st.replanSeq, st.rlAppends, st.rlRestarts, st.mapSwaps = 0, 0, 0, 0, 0
    st.lastDiag, st.lastS, st.lastSpeed, st.lastVLat, st.lastRoadDist = nil, 0, 0, 0, nil
    st.ext.packSlot, st.ext.packSize, st.ext.emptyChainCount = 1, 1, 0
    st.ext.lastPosZ, st.ext.lastDamage, st.ext.driverState = nil, 0, nil
    st.ext.lastTrace, st.ext.telemetryActive, st.ext.lastReplanS, st.ext.pendingLineLaunch = nil, false, nil, nil
  end
  reset()

  configMod.attach(self, M, trackMod, cmdMod, st)

  function self.spawn(a, playerVeh, stage, trackIn, playerPose, spec)
    self.despawn()
    st.track, st.cps = trackIn, stage.checkpoints
    local s = trackMod.progress(st.track, playerPose)
    local dx, dy
    if s then dx, dy = trackMod.direction(a, st.track, s) end
    if not dx then reset() return false, 'Route geometry is unavailable.' end
    st.cpS = {}
    for i, cp in ipairs(st.cps) do st.cpS[i] = trackMod.progress(st.track, cp) end
    -- 2-by-X starting grid with player always last: slot 1 starts head-to-head beside the player,
    -- slot 2 ahead of player, slot 3 ahead of slot 1, etc.
    local slot = (spec and spec.slot) or 1
    local pos = playerVeh:getPosition()
    local rx, ry = dy, -dx -- rightward unit normal
    local p0 = trackMod.pointAt(st.track, s)
    local cx0, cy0 = a.toGame(p0.lat, p0.lon, 0)
    local playerLat = cx0 and ((pos.x - cx0) * rx + (pos.y - cy0) * ry) or 0
    local playerCol = math.max(-1.5, math.min(1.5, playerLat))
    local otherSide = playerCol >= 0 and -1 or 1
    local row = math.floor(slot / 2)
    local latOff = (slot % 2 == 1) and (otherSide * M.SPAWN_LAT_M) or 0
    local colLat = playerCol + latOff
    local ax, ay = pos.x + rx * latOff + dx * (row * M.SPAWN_AHEAD_M), pos.y + ry * latOff + dy * (row * M.SPAWN_AHEAD_M)
    local az = pathMod.groundZ(a, ax, ay, pos.z)
    local at = vec3(ax, ay, az + 0.3)
    local sdx, sdy = dx, dy
    if row >= 1 then
      local gridS = math.min(st.track.total, s + row * M.SPAWN_AHEAD_M)
      local pt = trackMod.pointAt(st.track, gridS)
      local gx, gy = a.toGame(pt.lat, pt.lon, 0)
      local gdx, gdy = trackMod.direction(a, st.track, gridS)
      if gx and gdx then
        local grx, gry = gdy, -gdx
        local sx, sy = gx + grx * colLat, gy + gry * colLat
        local gz = pathMod.groundZ(a, sx, sy, pos.z)
        at = vec3(sx, sy, gz + 0.5)
        sdx, sdy = gdx, gdy
      end
    end
    local playerModel = playerVeh.JBeam or (playerVeh.getJBeamFilename and playerVeh:getJBeamFilename())
    local model = (spec and spec.model) or playerModel
    local cfg = (spec and spec.config ~= nil) and spec.config or (model == playerModel and playerVeh.partConfig or nil)
    local vehName = slot == 1 and 'earthRally_rival' or ('earthRally_rival_' .. slot)
    local options = { pos = at, rot = quatFromDir(vec3(sdx, sdy, 0), vec3(0, 0, 1)),
      autoEnterVehicle = false, vehicleName = vehName, config = cfg }
    if spec and spec.paintName then
      options.paintName = spec.paintName
    elseif spec and spec.paint then
      options.paint = spec.paint
    else
      local paint = rawget(_G, 'createVehiclePaint')
      if paint then
        local ok, value = pcall(paint, { x = 0.1, y = 0.3, z = 1, w = 1 }, { 0.3, 0.4, 0.8, 0 })
        if ok then options.paint = value end
      end
    end
    local ok, obj = pcall(core_vehicles.spawnNewVehicle, model, options)
    if not ok or not obj then
      reset()
      return false, 'Could not spawn the rival: ' .. tostring(obj)
    end
    st.id, st.state, st.age, st.owned = obj:getID(), 'spawned', 0, true
    st.label = (spec and spec.label) or model or 'Rival'
    st.className = spec and spec.className or nil
    st.pi = spec and spec.pi or nil
    st.aggressionOffset = (spec and spec.aggressionOffset) or 0
    st.driveOffset = (spec and spec.driveOffset) or 0
    st.ext.packSlot = (spec and spec.slot) or 1
    st.ext.packSize = (spec and spec.packSize) or 1
    return true
  end

  -- Attach the AI driver directly to an existing vehicle (e.g. the player's car in Watch AI mode).
  -- Never deletes the vehicle on despawn, and skips lead-pacing / ahead-holds since the player streams the world.
  function self.attach(a, veh, stage, trackIn)
    self.despawn()
    if not (veh and veh.getID and trackIn and stage and stage.checkpoints) then
      return false, 'Could not attach AI to vehicle.'
    end
    st.track, st.cps = trackIn, stage.checkpoints
    st.cpS = {}
    for i, cp in ipairs(st.cps) do st.cpS[i] = trackMod.progress(st.track, cp) end
    st.id, st.state, st.age, st.owned = veh:getID(), 'held', 0, false
    return true
  end

  function self.isReady() return st.state == 'held' end

  function self.revForLaunch()
    if not st.owned or st.state ~= 'held' or st.launchRevved then return end
    local obj = cmdMod.object(st.id)
    if not obj then return end
    st.launchRevved = true
    local throttle = 0.55 + (math.random() - 0.5) * 0.20
    cmdMod.command(obj, string.format(
      "if electrics and electrics.setIgnitionLevel and electrics.values and (electrics.values.engineRunning or 0) < 1 and (electrics.values.ignitionLevel or 0) < 3 then "
        .. "electrics.setIgnitionLevel(3) end; "
        .. "if input and input.event then input.event('throttle', %.2f, 1) end",
      throttle))
  end

  -- dtReal / dtSim: frame times; playerPose: the player's pose; runTime: the run clock before this frame.
  function self.update(a, dtReal, dtSim, playerPose, runTime, nearby)
    if st.state == 'none' or st.state == 'lost' then return true end
    local obj = cmdMod.object(st.id)
    if not obj then
      st.state, st.gap = 'lost', nil
      return false, 'The rival vehicle was removed.'
    end
    if st.state == 'spawned' then
      st.age = st.age + math.max(0, dtReal or 0)
      if st.age >= M.SETTLE_S then
        local ok, why = cmdMod.freeze(obj, true)
        if not ok then return false, why end
        st.state = 'held'
      end
      return true
    end
    if st.state ~= 'racing' or a.rebasing() then
      if a.rebasing() then
        st.prev, st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil, nil
        st.rlCommitted, st.rlCommittedEndS, st.rlForceStart, st.lastSpeedCap = nil, nil, false, nil
        if st.customDriver and not st.wasRebasing then
          cmdMod.command(obj, 'if earthRallyDriver then earthRallyDriver.setObstacles(nil); earthRallyDriver.setActive(false) end')
        end
        st.wasRebasing = true
      end
      return true
    end
    if st.wasRebasing then
      st.wasRebasing = false
      if st.customDriver then st.driveTimer = M.DRIVE_INTERVAL_S end
    end
    local pos = obj:getPosition()
    local lat, lon = a.toGeo(pos.x, pos.y, pos.z)
    if not lat then return true end
    local here = { lat = lat, lon = lon }
    st.lastGeo = here
    st.ext.lastPosZ = pos.z
    if st.ext.telemetryActive then
      local mp = rawget(_G, 'map')
      local mo = mp and mp.objects and mp.objects[st.id]
      if mo and type(mo.damage) == 'number' then st.ext.lastDamage = mo.damage end
    end
    local s, index, roadDist = trackMod.progress(st.track, here, st.hint)
    st.hint = index
    st.lastS = s or st.lastS
    st.lastRoadDist = roadDist
    local vel = obj.getVelocity and obj:getVelocity()
    local rivalSpeed = vel and math.sqrt(vel.x ^ 2 + vel.y ^ 2 + vel.z ^ 2) or 0
    st.lastSpeed = rivalSpeed
    if vel and obj.getDirectionVector and obj.getDirectionVectorUp then
      local fwd, up = obj:getDirectionVector(), obj:getDirectionVectorUp()
      if fwd and up then
        local rx = fwd.y * up.z - fwd.z * up.y
        local ry = fwd.z * up.x - fwd.x * up.z
        local rz = fwd.x * up.y - fwd.y * up.x
        local rl = math.sqrt(rx * rx + ry * ry + rz * rz)
        st.lastVLat = rl > 1e-4 and ((vel.x * rx + vel.y * ry + vel.z * rz) / rl) or 0
      end
    end
    local playerS, pIndex
    if st.owned then
      playerS, pIndex = trackMod.progress(st.track, playerPose, st.playerHint)
      st.playerHint = pIndex
      st.gap = playerS and s and s - playerS or nil
    else
      playerS = s
      st.gap = s and 0 or nil
    end
    if st.owned and st.prev then
      local t = 0
      while st.cps[st.nextCp] do
        local hit = stages.entry(st.prev, here, st.cps[st.nextCp], t)
        if not hit then break end
        t = hit
        st.splits[st.nextCp] = runTime + dtSim * hit
        st.nextCp = st.nextCp + 1
        if not st.cps[st.nextCp] then
          st.finishTime, st.state = st.splits[st.nextCp - 1], 'finished'
          if M.DEBUG_LOG and st.logging and log then
            log('I', 'earthRally', string.format('rival: race end (finished in %.2f s)', st.finishTime))
          end
          st.logging = false
          recoveryMod.hold(st, cmdMod, obj)
          return true
        end
      end
    end
    st.prev = here
    if not st.gap then return true end
    local stepReal = math.max(0, dtReal or 0)
    if st.staleCooldown > 0 then st.staleCooldown = math.max(0, st.staleCooldown - stepReal) end
    if st.respawnWait > 0 then
      st.respawnWait = math.max(0, st.respawnWait - stepReal)
      if st.respawnWait > 0 then return true end
      cmdMod.command(obj, st.racingLine and cmdMod.RL_RELEASE_CMD or 'mapmgr.requestMap()')
      if st.kick then
        pcall(obj.applyClusterVelocityScaleAdd, obj, -1, 0, st.kick.x, st.kick.y, 0)
        cmdMod.command(obj, string.format(
          "if thrusters and type(thrusters.applyVelocity)=='function' then "
            .. "local d=obj:getDirectionVector(); local v=obj:getVelocity(); "
            .. "if v:dot(d)<%.2f then pcall(thrusters.applyVelocity, d*%.2f) end end",
          st.kick.speed - 1, st.kick.speed))
        st.kick = nil
      end
      st.driveTimer = M.DRIVE_INTERVAL_S
    end
    local slotOff = ((st.ext.packSlot or 1) - 1) * M.PACK_STAGGER_M
    if st.holding then
      st.stuckT, st.flipT = 0, 0
    else
      local rivalOnTerrain = st.owned and pathMod.onTerrain(a, pos.x, pos.y)
      local offBehind = st.owned and st.gap < 0 and (rivalOnTerrain == false or st.gap < -(M.MAX_BEHIND_M + slotOff))
      local crashed = recoveryMod.stuckOrFlipped(M, st, obj, dtSim)
      if crashed then st.crashes = st.crashes + 1 end
      if offBehind or crashed then
        local okRespawn = false
        local repoS = math.max(0, playerS - (M.RESPAWN_BEHIND_M + slotOff))
        if not st.owned then
          okRespawn = recoveryMod.respawn(M, trackMod, cmdMod, st, a, obj, math.max(0, s - 15), 0, runTime, false, false)
        elseif crashed and not offBehind and st.gap >= 20 then
          okRespawn = recoveryMod.respawn(M, trackMod, cmdMod, st, a, obj, math.max(0, s), 0, runTime, false, false)
          if not okRespawn then
            okRespawn = recoveryMod.respawn(M, trackMod, cmdMod, st, a, obj, repoS, playerPose.speed, runTime, true, false)
          end
        else
          okRespawn = recoveryMod.respawn(M, trackMod, cmdMod, st, a, obj, repoS, playerPose.speed, runTime, true, offBehind and not crashed)
        end
        if not okRespawn then st.stuckT, st.flipT = 0, 0 end
        return true
      end
    end
    local cap, paceScale, boostAccel = nil, 1.0, 0.0
    if st.owned then
      local nearFinish = st.track and s and (st.track.total - s) < M.FINISH_EXEMPT_M
      local holdProbe = nil
      if st.gap > 0 then holdProbe = pathMod.terrainAt(trackMod, st.track, a, math.min(st.track.total, s + M.EDGE_HOLD_M)) end
      if st.holding then
        local resumeProbe = nil
        if st.gap > 0 then resumeProbe = pathMod.terrainAt(trackMod, st.track, a, math.min(st.track.total, s + M.EDGE_RESUME_M)) end
        if (resumeProbe == false) or ((not nearFinish) and st.gap > M.RESUME_AHEAD_M + slotOff) then
          recoveryMod.tickHold(M, st, cmdMod, obj, stepReal)
          return true
        end
        st.holding = false
        st.grace = M.GRACE_S
        st.driveTimer = M.DRIVE_INTERVAL_S
      elseif (holdProbe == false) or ((not nearFinish) and st.gap > M.HOLD_AHEAD_M + slotOff) then
        recoveryMod.hold(st, cmdMod, obj, holdProbe == false and 0.0 or M.HOLD_AHEAD_SPEED)
        return true
      end
      if st.customDriver then
        if not nearFinish then paceScale = trackMod.paceScale(M, st.gap, st.ext.packSlot, nearFinish) end
        boostAccel = trackMod.catchupBoost(M, st.gap, st.ext.packSlot)
      elseif not nearFinish then
        cap = trackMod.paceSpeed(M, st.gap, playerPose.speed, st.ext.packSlot)
      end
    end
    local effectiveNearby = nearby
    if not effectiveNearby and st.owned and playerPose and playerPose.lat and playerPose.lon then
      effectiveNearby = { { id = -1, lat = playerPose.lat, lon = playerPose.lon } }
    end
    st.driveTimer = st.driveTimer + stepReal
    st.speedTimer = st.speedTimer + stepReal
    if st.driveTimer >= M.DRIVE_INTERVAL_S then
      st.driveTimer = 0
      st.speedTimer = 0
      steerMod.steer(M, trackMod, cmdMod, pathMod, st, a, obj, s, pos, rivalSpeed, cap, playerPose and playerPose.speed or rivalSpeed, paceScale)
      cmdMod.applySpeed(M, st, obj, cap, paceScale, boostAccel)
      cmdMod.applyAggression(M, trackMod, st, obj, s, rivalSpeed)
      cmdMod.applyAwareness(M, trackMod, st, obj, s, rivalSpeed, here, effectiveNearby)
      cmdMod.applyCustomObstacles(st, a, obj, effectiveNearby)
    elseif st.speedTimer >= M.SPEED_INTERVAL_S then
      st.speedTimer = 0
      cmdMod.applySpeed(M, st, obj, cap, paceScale, boostAccel)
      cmdMod.applyAggression(M, trackMod, st, obj, s, rivalSpeed)
      cmdMod.applyAwareness(M, trackMod, st, obj, s, rivalSpeed, here, effectiveNearby)
      cmdMod.applyCustomObstacles(st, a, obj, effectiveNearby)
    end
    return true
  end

  function self.go()
    local obj = cmdMod.object(st.id)
    if st.state ~= 'held' or not obj then return false, 'The rival is not ready.' end
    if st.owned then
      local ok, why = cmdMod.freeze(obj, false)
      if not ok then return false, why end
    end
    local startTimer = math.max(0, M.DRIVE_INTERVAL_S - (st.driveOffset or 0))
    st.state, st.driveTimer, st.speedTimer, st.respawnWait, st.prev, st.grace = 'racing', startTimer, 0, 0, nil, M.GRACE_S
    st.planEnd, st.lastChain, st.lastRawIds, st.lastTail = nil, nil, nil, nil
    st.rlCommitted, st.rlCommittedEndS, st.rlForceStart = nil, nil, false
    st.lastSpeedCap, st.lastPaceScale, st.lastBoostAccel, st.lastSentAgg, st.lastSentAware, st.launchRevved = nil, nil, nil, nil, nil, false
    st.ext.pendingLineLaunch = nil
    st.logging = M.DEBUG_LOG
    if st.logging and log then
      log('I', 'earthRally', string.format(
        'rival: race start (aggression=%.2f avoidCars=%s racing=%s rubberBand=%s owned=%s)',
        cmdMod.effectiveAggression(M, st), st.avoidCars and 'on' or 'off', tostring(st.racing), tostring(st.rubberBand), tostring(st.owned)))
    end
    cmdMod.command(obj, "if input and input.event then input.event('throttle', 0, 1) end; mapmgr.requestMap()")
    if st.pedalAssist then cmdMod.command(obj, cmdMod.pedalAssistCmd(true)) end
    if st.customDriver then cmdMod.command(obj, cmdMod.customDriverCmd(true)) end
    if not st.customDriver and st.debugDraw ~= 'off' then cmdMod.command(obj, cmdMod.debugDrawSnippet(st.debugDraw)) end
    return true
  end

  function self.onMapUpdate(vehId) return recoveryMod.onMapUpdate(M, st, vehId) end
  function self.requestReplan(vehId) return recoveryMod.requestReplan(M, st, vehId) end
  function self.onRebasing() return recoveryMod.onRebasing(st, cmdMod) end
  function self.rebased() return recoveryMod.rebased(M, st, cmdMod) end
  function self.graphChanged() return recoveryMod.graphChanged(st) end

  function self.despawn()
    if st.logging and log then log('I', 'earthRally', 'rival: race end (despawned/cancelled)') end
    local obj = cmdMod.object(st.id)
    if obj then
      if st.owned then
        cmdMod.command(obj, "if input and input.event then input.event('throttle', 0, 1) end; " .. cmdMod.customDriverCmd(false) .. "; " .. cmdMod.pedalAssistCmd(false))
        if obj.delete then pcall(obj.delete, obj) end
      else
        cmdMod.command(obj,
          "ai.setMode('disabled'); "
            .. "if input and input.event then input.event('throttle', 0, 1) end; "
            .. "if ai.setSpeedProfileMode then ai.setSpeedProfileMode(nil) end; "
            .. cmdMod.customDriverCmd(false) .. "; "
            .. cmdMod.pedalAssistCmd(false) .. "; "
            .. "if ai.setVehicleDebugMode then ai.setVehicleDebugMode({debugMode='off'}) end; "
            .. cmdMod.RL_RESTORE_CMD)
      end
    end
    reset()
  end

  return self
end

return M
