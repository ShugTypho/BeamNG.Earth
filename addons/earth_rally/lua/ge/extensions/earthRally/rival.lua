local M = {}
local stages = require('earthRally/stages')
local EARTH_M = 6371000

M.CHAIN_STEP_M = 25
M.CHAIN_COUNT = 16
M.REPLAN_BELOW_M = 200
M.PACE_START_M = 120
M.PACE_FULL_M = 180
M.PACE_MAX_SPEED = 50
M.PACE_MIN_SPEED = 8
M.HOLD_AHEAD_M = 210
M.RESUME_AHEAD_M = 200
M.MAX_BEHIND_M = 350
M.RESPAWN_BEHIND_M = 30
M.RESPAWN_MAX_SPEED = 25
M.SPAWN_AHEAD_M = 8
M.SETTLE_S = 1
M.RESPAWN_SETTLE_S = 1
M.DRIVE_INTERVAL_S = 1
M.SPEED_INTERVAL_S = 0.2
M.ROAD_REACH_M = 20
M.NODE_REACH_M = 40
M.NODE_MIN_AHEAD_M = 15
M.UNLIMITED_SPEED = 200
M.AGGRESSION = 0.7
M.AGGRESSION_MIN = 0.3
M.AGGRESSION_MAX = 1.5
M.AVOID_CARS = false
M.RACING = true
M.GRACE_S = 6
M.STUCK_SPEED = 2
M.STUCK_S = 4
M.FLIP_UP = 0.35
M.FLIP_S = 1.5

local function offset(p, origin)
  local dlon = (p.lon - origin.lon + 180) % 360 - 180
  return math.rad(dlon) * EARTH_M * math.cos(math.rad(origin.lat)), math.rad(p.lat - origin.lat) * EARTH_M
end

-- The route as lat/lon points with the distance along it at each point.
function M.track(points)
  local pts, cum = {}, {}
  for _, p in ipairs(points or {}) do
    -- the Earth API gives {lat, lon} pairs; accept named fields too
    if type(p) == 'table' and type(p[1]) == 'number' and type(p[2]) == 'number' then
      p = { lat = p[1], lon = p[2] }
    end
    if type(p) == 'table' and type(p.lat) == 'number' and type(p.lon) == 'number' then
      local last = pts[#pts]
      if not last then
        pts[1], cum[1] = { lat = p.lat, lon = p.lon }, 0
      else
        local d = stages.distance(p, last)
        if d > 0.5 then
          pts[#pts + 1], cum[#cum + 1] = { lat = p.lat, lon = p.lon }, cum[#cum] + d
        end
      end
    end
  end
  if #pts < 2 then return nil end
  return { pts = pts, cum = cum, total = cum[#cum] }
end

local function scan(track, p, first, last)
  local bestS, bestI, bestD
  for i = first, last do
    local ax, ay = offset(track.pts[i], p)
    local bx, by = offset(track.pts[i + 1], p)
    local dx, dy = bx - ax, by - ay
    local len2 = dx * dx + dy * dy
    local t = len2 > 0 and math.max(0, math.min(1, -(ax * dx + ay * dy) / len2)) or 0
    local qx, qy = ax + t * dx, ay + t * dy
    local d = math.sqrt(qx * qx + qy * qy)
    if not bestD or d < bestD then
      bestD, bestI = d, i
      bestS = track.cum[i] + t * (track.cum[i + 1] - track.cum[i])
    end
  end
  return bestS, bestI, bestD
end

-- Distance along the track of the point nearest to p. hint: the segment index of an earlier answer, which
-- narrows the search unless p is far from it.
function M.progress(track, p, hint)
  local n = #track.pts - 1
  if hint then
    local s, i, d = scan(track, p, math.max(1, hint - 5), math.min(n, hint + 80))
    if d and d < 150 then return s, i, d end
  end
  return scan(track, p, 1, n)
end

function M.pointAt(track, s)
  s = math.max(0, math.min(track.total, s))
  local lo, hi = 1, #track.pts - 1
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if track.cum[mid] <= s then lo = mid else hi = mid - 1 end
  end
  local a, b = track.pts[lo], track.pts[lo + 1]
  local span = track.cum[lo + 1] - track.cum[lo]
  local t = span > 0 and (s - track.cum[lo]) / span or 0
  return { lat = a.lat + t * (b.lat - a.lat), lon = a.lon + t * (b.lon - a.lon) }
end

local function normalize(dx, dy)
  local l = math.sqrt(dx * dx + dy * dy)
  if l < 1e-6 then return 0, 1 end
  return dx / l, dy / l
end

-- Game-frame travel direction of the track at distance s.
local function direction(a, track, s)
  local p0, p1 = M.pointAt(track, s), M.pointAt(track, s + 10)
  local x0, y0 = a.toGame(p0.lat, p0.lon, 0)
  local x1, y1 = a.toGame(p1.lat, p1.lon, 0)
  if not (x0 and x1) then return nil end
  return normalize(x1 - x0, y1 - y0)
end

-- Speed cap (m/s) when the rival is far ahead of the player, or nil for unrestricted pace.
-- Smoothly tapers toward the player's speed so the rival stays inside the streamed terrain block
-- instead of braking to a stop at a hard threshold.
function M.paceSpeed(gapVal, playerSpeed)
  if not gapVal or gapVal <= M.PACE_START_M then return nil end
  local ps = math.max(0, tonumber(playerSpeed) or 0)
  local lo = math.max(M.PACE_MIN_SPEED, ps * 0.85)
  if gapVal >= M.PACE_FULL_M then return lo end
  local t = (gapVal - M.PACE_START_M) / (M.PACE_FULL_M - M.PACE_START_M)
  local hi = math.max(M.PACE_MAX_SPEED, ps + 15)
  return hi + t * (lo - hi)
end

local function speedSnippet(cap)
  return string.format("ai.setSpeedMode('limit'); ai.setSpeed(%.2f)", cap or M.UNLIMITED_SPEED)
end

local function bridge()
  local b = rawget(_G, 'core_vehicleBridge')
  return b and b.executeAction and b or nil
end

function M.new()
  local self = {}
  local id, state, age, track, cps, cpS
  local nextCp, prev, splits, finishTime, gap
  local hint, playerHint, driveTimer, speedTimer, respawnWait, planEnd, lastChain, lastTail, lastSpeedCap, holding, assisted
  local grace, stuckT, flipT, kick
  local aggression = M.AGGRESSION
  local avoidCars = M.AVOID_CARS
  local racing = M.RACING

  local function reset()
    id, state, age, track, cps, cpS = nil, 'none', 0, nil, nil, nil
    nextCp, prev, splits, finishTime, gap = 1, nil, {}, nil, nil
    hint, playerHint, driveTimer, speedTimer, respawnWait = nil, nil, 0, 0, 0
    planEnd, lastChain, lastTail, lastSpeedCap, holding, assisted = nil, nil, nil, nil, false, false
    grace, stuckT, flipT, kick = 0, 0, 0, nil
  end
  reset()

  local function object()
    local find = rawget(_G, 'getObjectByID')
    return id and find and find(id) or nil
  end

  local function freeze(obj, value)
    local b = bridge()
    if not b then return false, 'Vehicle freeze control is unavailable.' end
    local ok, result = pcall(b.executeAction, obj, 'setFreeze', value)
    if not ok then return false, tostring(result) end
    if result == false then return false, 'The rival could not be ' .. (value and 'held.' or 'released.') end
    return true
  end

  local function command(obj, text)
    pcall(obj.queueLuaCommand, obj, text)
  end

  -- Send the AI a chain of road nodes along the route, so it plans a whole stretch instead of one target.
  -- planEnd: the route distance of the last node sent; the chain is renewed with enough runway to avoid
  -- stock end-of-path braking. When the renewed chain overlaps the previous tail along adjacent graph edges,
  -- extend seamlessly with ai.setPath(suffix) instead of restarting driveUsingPath. Between renewals, a
  -- non-forcing heartbeat restarts the AI only if it dropped out of manual mode or received a new road graph.
  local function steer(a, obj, s, pos, speed, cap)
    local horizon = math.max(M.REPLAN_BELOW_M, (speed or 0) * 6)
    local needReplan = not planEnd or (planEnd < track.total and planEnd - s <= horizon)
    local extChain
    if needReplan then
      local mp = rawget(_G, 'map')
      if not (mp and mp.getMap and mp.findClosestRoad) then return end
      local nodes = mp.getMap().nodes
      local dx, dy = direction(a, track, s)
      local chain, rawIds, seen, endS = {}, {}, {}, nil
      for k = 1, M.CHAIN_COUNT do
        local at = math.min(track.total, s + k * M.CHAIN_STEP_M)
        local target = M.pointAt(track, at)
        local x, y = a.toGame(target.lat, target.lon, 0)
        if not x then break end
        local n1, n2, roadDist = mp.findClosestRoad(vec3(x, y, pos.z))
        if roadDist and roadDist > M.ROAD_REACH_M then break end
        local best, bestD, sawBehind = nil, nil, false
        local minAhead = at >= track.total and 0 or M.NODE_MIN_AHEAD_M
        for _, name in ipairs({ n1 or false, n2 or false }) do
          local node = name and nodes[name]
          if node then
            local d = math.sqrt((node.pos.x - x) ^ 2 + (node.pos.y - y) ^ 2)
            local ahead = (not dx) or ((node.pos.x - pos.x) * dx + (node.pos.y - pos.y) * dy)
            if #chain == 0 and dx and ahead < minAhead then
              if roadDist or d <= M.NODE_REACH_M then sawBehind = true end
            elseif not bestD or d < bestD then
              best, bestD = name, d
            end
          end
        end
        if best and (roadDist or bestD <= M.NODE_REACH_M) then
          if not seen[best] then
            seen[best] = true
            rawIds[#rawIds + 1] = best
            chain[#chain + 1] = string.format('%q', tostring(best))
          end
          endS = at
        elseif not sawBehind then
          break
        end
        if at >= track.total then break end
      end
      if #chain == 0 then return end
      if lastTail then
        for i = 1, #rawIds do
          if rawIds[i] == lastTail then
            if i < #rawIds then
              local suffix = {}
              for j = i, #chain do suffix[#suffix + 1] = chain[j] end
              extChain = table.concat(suffix, ',')
            else
              needReplan = false
            end
            break
          end
        end
      end
      planEnd = endS
      lastChain = table.concat(chain, ',')
      lastTail = rawIds[#rawIds]
    end
    if not lastChain then return end
    if needReplan then lastSpeedCap = cap end
    local targetSpeed = cap or M.UNLIMITED_SPEED
    local atFinish = planEnd and planEnd >= track.total
    local wpSpeedsArg = atFinish and ", wpSpeeds={[wp[#wp]]=100}" or ""
    command(obj, string.format(
      "local md=mapmgr and mapmgr.mapData; local wp={%s}; local ext=%s; local ok=md and md.graph~=nil; "
        .. "if ok then for i=1,#wp do if not md.graph[wp[i]] then ok=false break end end end; "
        .. "if not ok then if mapmgr and mapmgr.requestMap then mapmgr.requestMap() end "
        .. "else local adj=ext and #ext>1; if adj then for i=1,#ext-1 do "
        .. "if not (md.graph[ext[i]] and md.graph[ext[i]][ext[i+1]]) then adj=false break end end end; "
        .. "if adj and ai.mode=='manual' and _earthRallyMap==md then ai.setPath(ext); %s "
        .. "elseif %s or ai.mode~='manual' or _earthRallyMap~=md then "
        .. "ai.driveUsingPath{wpTargetList=wp%s, driveInLane='off', avoidCars='%s', aggression=%.2f, routeSpeedMode='limit', routeSpeed=%.2f}; "
        .. "%s; ai.setAggression(%.2f); if ai.setRacing then ai.setRacing(%s) end; _earthRallyMap=md end end",
      lastChain, extChain and ('{' .. extChain .. '}') or 'nil', speedSnippet(cap),
      needReplan and 'true' or 'false', wpSpeedsArg, avoidCars and 'on' or 'off', aggression, targetSpeed,
      speedSnippet(cap), aggression, racing and 'true' or 'false'))
  end

  local function applySpeed(obj, cap)
    local changed = (cap == nil) ~= (lastSpeedCap == nil)
      or (cap and lastSpeedCap and math.abs(cap - lastSpeedCap) >= 0.5)
    if not changed then return end
    lastSpeedCap = cap
    command(obj, speedSnippet(cap))
  end

  local function hold(obj)
    holding, planEnd, lastChain, lastTail, lastSpeedCap = true, nil, nil, nil, nil
    command(obj, "ai.setMode('stop')")
  end

  -- Put the rival back on the route behind the player, upright and moving at the player's speed, with the
  -- checkpoints it skipped counted as passed. Used when it is far behind, stuck or flipped.
  local function respawn(a, obj, playerS, speed, runTime)
    local s = math.max(0, playerS - M.RESPAWN_BEHIND_M)
    local pt = M.pointAt(track, s)
    local x, y, z = a.toGame(pt.lat, pt.lon, 0)
    local dx, dy = direction(a, track, s)
    local teleporter = rawget(_G, 'spawn')
    if not (x and dx and teleporter and teleporter.safeTeleport) then return end
    local ground = a.groundHeight and a.groundHeight(x, y)
    local ok = pcall(teleporter.safeTeleport, obj, vec3(x, y, (ground or z) + 1),
      quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
    if not ok then return end
    -- Launch once the reset has settled, alongside the first steer command, capped so a corner respawn is safe.
    local launchV = math.min(M.RESPAWN_MAX_SPEED, math.max(0, tonumber(speed) or 0))
    kick = launchV > 1 and { x = dx * launchV, y = dy * launchV, speed = launchV } or nil
    prev, planEnd, lastChain, lastTail, lastSpeedCap, assisted, holding = nil, nil, nil, nil, nil, true, false
    driveTimer, speedTimer, respawnWait, grace, stuckT, flipT = 0, 0, M.RESPAWN_SETTLE_S, M.GRACE_S, 0, 0
    while cps[nextCp] and cpS[nextCp] <= s do
      splits[nextCp] = runTime
      nextCp = nextCp + 1
    end
    if not cps[nextCp] then finishTime, state = runTime, 'finished' end
  end

  local function stuckOrFlipped(obj, dtSim)
    local vel = obj.getVelocity and obj:getVelocity()
    local up = obj.getDirectionVectorUp and obj:getDirectionVectorUp()
    local speed = vel and math.sqrt(vel.x ^ 2 + vel.y ^ 2 + vel.z ^ 2) or math.huge
    grace = math.max(0, grace - dtSim)
    if grace > 0 then return false end
    stuckT = speed < M.STUCK_SPEED and stuckT + dtSim or 0
    flipT = (up and up.z < M.FLIP_UP) and flipT + dtSim or 0
    return stuckT >= M.STUCK_S or flipT >= M.FLIP_S
  end

  function self.spawn(a, playerVeh, stage, trackIn, playerPose)
    self.despawn()
    track, cps = trackIn, stage.checkpoints
    local s = M.progress(track, playerPose)
    local dx, dy
    if s then dx, dy = direction(a, track, s) end
    if not dx then reset() return false, 'Route geometry is unavailable.' end
    cpS = {}
    for i, cp in ipairs(cps) do cpS[i] = M.progress(track, cp) end
    local pos = playerVeh:getPosition()
    local at = vec3(pos.x + dx * M.SPAWN_AHEAD_M, pos.y + dy * M.SPAWN_AHEAD_M, pos.z + 0.3)
    local options = { pos = at, rot = quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)),
      autoEnterVehicle = false, vehicleName = 'earthRally_rival', config = playerVeh.partConfig }
    local paint = rawget(_G, 'createVehiclePaint')
    if paint then
      local ok, value = pcall(paint, { x = 0.1, y = 0.3, z = 1, w = 1 }, { 0.3, 0.4, 0.8, 0 })
      if ok then options.paint = value end
    end
    local model = playerVeh.JBeam
    if not model and playerVeh.getJBeamFilename then model = playerVeh:getJBeamFilename() end
    local ok, obj = pcall(core_vehicles.spawnNewVehicle, model, options)
    if not ok or not obj then
      reset()
      return false, 'Could not spawn the rival: ' .. tostring(obj)
    end
    id, state, age = obj:getID(), 'spawned', 0
    return true
  end

  function self.isReady() return state == 'held' end

  -- dtReal / dtSim: frame times; playerPose: the player's pose; runTime: the run clock before this frame.
  function self.update(a, dtReal, dtSim, playerPose, runTime)
    if state == 'none' or state == 'lost' then return true end
    local obj = object()
    if not obj then
      state = 'lost'
      return false, 'The rival vehicle was removed.'
    end
    if state == 'spawned' then
      age = age + math.max(0, dtReal or 0)
      if age >= M.SETTLE_S then
        local ok, why = freeze(obj, true)
        if not ok then return false, why end
        state = 'held'
      end
      return true
    end
    if state ~= 'racing' or a.rebasing() then
      if a.rebasing() then prev, planEnd, lastChain, lastTail, lastSpeedCap = nil, nil, nil, nil, nil end
      return true
    end
    local pos = obj:getPosition()
    local lat, lon = a.toGeo(pos.x, pos.y, pos.z)
    if not lat then return true end
    local here = { lat = lat, lon = lon }
    local s, index = M.progress(track, here, hint)
    hint = index
    local playerS, pIndex = M.progress(track, playerPose, playerHint)
    playerHint = pIndex
    gap = playerS and s and s - playerS or nil
    if prev then
      local t = 0
      while cps[nextCp] do
        local hit = stages.entry(prev, here, cps[nextCp], t)
        if not hit then break end
        t = hit
        splits[nextCp] = runTime + dtSim * hit
        nextCp = nextCp + 1
        if not cps[nextCp] then
          finishTime, state = splits[nextCp - 1], 'finished'
          hold(obj)
          return true
        end
      end
    end
    prev = here
    if not gap then return true end
    local stepReal = math.max(0, dtReal or 0)
    if respawnWait > 0 then
      respawnWait = math.max(0, respawnWait - stepReal)
      if respawnWait > 0 then return true end
      command(obj, 'mapmgr.requestMap()')
      if kick then
        pcall(obj.applyClusterVelocityScaleAdd, obj, -1, 0, kick.x, kick.y, 0)
        command(obj, string.format(
          "if thrusters and type(thrusters.applyVelocity)=='function' then "
            .. "local d=obj:getDirectionVector(); local v=obj:getVelocity(); "
            .. "if v:dot(d)<%.2f then pcall(thrusters.applyVelocity, d*%.2f) end end",
          kick.speed - 1, kick.speed))
        kick = nil
      end
      driveTimer = M.DRIVE_INTERVAL_S
    end
    if holding then
      stuckT, flipT = 0, 0
    elseif gap < -M.MAX_BEHIND_M or stuckOrFlipped(obj, dtSim) then
      respawn(a, obj, playerS, playerPose.speed, runTime)
      return true
    end
    if holding then
      if gap > M.RESUME_AHEAD_M then return true end
      holding = false
      driveTimer = M.DRIVE_INTERVAL_S
    elseif gap > M.HOLD_AHEAD_M then
      hold(obj)
      return true
    end
    local cap = M.paceSpeed(gap, playerPose.speed)
    driveTimer = driveTimer + stepReal
    speedTimer = speedTimer + stepReal
    if driveTimer >= M.DRIVE_INTERVAL_S then
      driveTimer = 0
      speedTimer = 0
      local vel = obj.getVelocity and obj:getVelocity()
      local rivalSpeed = vel and math.sqrt(vel.x ^ 2 + vel.y ^ 2 + vel.z ^ 2) or 0
      steer(a, obj, s, pos, rivalSpeed, cap)
      applySpeed(obj, cap)
    elseif speedTimer >= M.SPEED_INTERVAL_S then
      speedTimer = 0
      applySpeed(obj, cap)
    end
    return true
  end

  function self.go()
    local obj = object()
    if state ~= 'held' or not obj then return false, 'The rival is not ready.' end
    local ok, why = freeze(obj, false)
    if not ok then return false, why end
    state, driveTimer, speedTimer, respawnWait, prev, grace = 'racing', M.DRIVE_INTERVAL_S, 0, 0, nil, M.GRACE_S
    planEnd, lastChain, lastTail, lastSpeedCap = nil, nil, nil, nil
    command(obj, 'mapmgr.requestMap()')
    return true
  end

  -- How hard the AI drives (0.3 to 1.5); applies to the running rival at once.
  function self.setAggression(value)
    value = tonumber(value)
    if not value or value ~= value then return false, 'Invalid aggression.' end
    aggression = math.max(M.AGGRESSION_MIN, math.min(M.AGGRESSION_MAX, value))
    local obj = object()
    if obj and state == 'racing' and not holding then command(obj, string.format('ai.setAggression(%.2f)', aggression)) end
    return true
  end

  -- Whether the AI brakes/swerves for other vehicles; applies to the running rival at once.
  function self.setAvoidCars(value)
    if type(value) ~= 'boolean' then return false, 'Invalid avoid-cars setting.' end
    avoidCars = value
    local obj = object()
    if obj and state == 'racing' and not holding then
      local mode = avoidCars and 'on' or 'off'
      command(obj, string.format("if ai.setAvoidCars then ai.setAvoidCars('%s') end", mode))
    end
    return true
  end

  -- Whether BeamNG's AI racing mode is enabled; applies to the running rival at once.
  function self.setRacing(value)
    if type(value) ~= 'boolean' then return false, 'Invalid race-mode setting.' end
    racing = value
    local obj = object()
    if obj and state == 'racing' and not holding then
      command(obj, string.format('if ai.setRacing then ai.setRacing(%s) end', racing and 'true' or 'false'))
    end
    return true
  end

  -- The graph was replaced by a rebase or a streamed navgraph reload: ask the AI for its path again.
  function self.rebased() prev, planEnd, lastChain, lastTail, lastSpeedCap = nil, nil, nil, nil, nil end
  function self.graphChanged() planEnd, lastChain, lastTail = nil, nil, nil end

  function self.despawn()
    local obj = object()
    if obj and obj.delete then pcall(obj.delete, obj) end
    reset()
  end

  function self.status()
    local done = 0
    for _ in pairs(splits) do done = done + 1 end
    return { state = state, checkpoints = done, splits = splits, finishTime = finishTime, gap = gap,
      holding = holding, assisted = assisted, aggression = aggression, avoidCars = avoidCars, racing = racing }
  end

  return self
end

return M
