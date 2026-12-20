local M = {}
local stages = require('earthRally/stages')
local raceline = require('earthRally/raceline')
local EARTH_M = 6371000

M.CHAIN_STEP_M = 25
M.CHAIN_COUNT = 16
M.CHAIN_SPAN_M = 450
M.REPLAN_BELOW_M = 200
M.PACE_START_M = 300
M.PACE_FULL_M = 360
M.PACE_MAX_SPEED = 50
M.PACE_MIN_SPEED = 8
M.HOLD_AHEAD_M = 400
M.RESUME_AHEAD_M = 380
M.EDGE_HOLD_M = 90
M.EDGE_RESUME_M = 120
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
M.TAIL_GRIP = 7.0
M.TAIL_SPEED_MIN = 12
M.TAIL_SPEED_MAX = 65
M.AGGRESSION = 1.0
M.AGGRESSION_MIN = 0.3
M.AGGRESSION_MAX = 2.0
M.AVOID_CARS = true
M.RACING = true
M.RUBBER_BAND = false
M.GRIP_ASSIST = false
M.RACING_LINE = false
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
M.DOWNFORCE_COEF = 0.002
M.DOWNFORCE_MAX = 4.0
M.SLIP_DEADZONE = 1.5
M.SLIP_DAMP = 2.5
M.BOOST_ACCEL = 1.0
M.DEBUG_LOG = false
M.DEBUG_DRAW = 'off'
M.USE_AI_PARAMS = true
M.TURN_FORCE = 3.5
M.EDGE_DIST = 0.0
M.AWARENESS_FORCE = 0.25
M.LOOK_AHEAD_KV = 0.60
M.FRICTION_MULT = 1.10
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

-- 3-point Menger curvature (1/m) of the GPS track around distance s.
local function trackKappaAt(track, s, halfW)
  local w = halfW or 20
  local s1 = math.max(0, math.min(track.total, s))
  local s0 = math.max(0, s1 - w)
  local s2 = math.min(track.total, s1 + w)
  if s2 - s0 < 10 then return 0 end
  local p0, p1, p2 = M.pointAt(track, s0), M.pointAt(track, s1), M.pointAt(track, s2)
  local ax, ay = offset(p0, p1)
  local bx, by = offset(p2, p1)
  local a = math.sqrt(ax * ax + ay * ay)
  local b = math.sqrt(bx * bx + by * by)
  local cx, cy = bx - ax, by - ay
  local c = math.sqrt(cx * cx + cy * cy)
  local denom = a * b * c
  if denom < 1e-3 then return 0 end
  return 2 * math.abs(ay * bx - ax * by) / denom
end

-- Safe exit speed (m/s) for the tail waypoint of a rolling chain, computed from 3-point Menger curvature
-- around distance s. Prevents stock AI dead-end braking (0 m/s) on straights without overcooking corners.
function M.tailSpeed(track, s)
  if not (track and track.total) then return M.TAIL_SPEED_MAX end
  local kappa = trackKappaAt(track, s, 20)
  if kappa < 1e-4 then return M.TAIL_SPEED_MAX end
  local v = math.sqrt(M.TAIL_GRIP / kappa)
  return math.max(M.TAIL_SPEED_MIN, math.min(M.TAIL_SPEED_MAX, v))
end

-- Peak upcoming track curvature (1/m) over a speed-scaled lookahead window (100-180 m).
function M.curvatureAhead(track, s, speed)
  if not (track and track.total and s) then return 0 end
  local lookM = math.max(100, math.min(180, (speed or 25) * 4.5))
  local maxK = 0
  local step = 20
  for d = 15, lookM, step do
    local at = s + d
    if at > track.total then break end
    local k = trackKappaAt(track, at, 20)
    if k > maxK then maxK = k end
  end
  return maxK
end

-- Scale base aggression up on straights/fast sweepers and down before tight corners.
function M.scheduledAggression(baseAgg, maxKappa)
  local span = M.AGG_KAPPA_TIGHT - M.AGG_KAPPA_FAST
  local t = span > 1e-6 and math.max(0, math.min(1, ((maxKappa or 0) - M.AGG_KAPPA_FAST) / span)) or 0
  local delta = M.AGG_STRAIGHT_BONUS * (1 - t) - M.AGG_TIGHT_DROP * t
  return math.max(M.AGGRESSION_MIN, math.min(M.AGGRESSION_MAX, baseAgg + delta))
end

local function speedSnippet(cap)
  return string.format("ai.setSpeedMode('limit'); ai.setSpeed(%.2f)", cap or M.UNLIMITED_SPEED)
end

local function bridge()
  local b = rawget(_G, 'core_vehicleBridge')
  return b and b.executeAction and b or nil
end

local PARAM_LIMITS = {
  turnForceCoef = { 0, 5 },
  edgeDist = { -2, 2 },
  awarenessForceCoef = { 0, 2 },
  lookAheadKv = { 0.3, 1.0 },
  staticFrictionCoefMult = { 0.75, 1.5 },
  boostAccel = { 0, 3 },
  lineMargin = { raceline.MARGIN_MIN, raceline.MARGIN_MAX },
}

local DEBUG_MODES = { off = true, trajectory = true, speeds = true }

local function debugDrawSnippet(mode)
  return string.format("if ai.setVehicleDebugMode then ai.setVehicleDebugMode({debugMode='%s'}) end", mode)
end

-- Release the vehicle-side mapmgr.setMap hold (used on rebase, Racing line Off, respawn, or despawn)
-- and flush any deferred navgraph swap so stock mapmgr state stays completely clean.
local RL_RELEASE_CMD =
  "_earthRallyRLHold=false; "
  .. "local md=mapmgr and mapmgr.mapData; "
  .. "if md and _earthRallyRLMap==md and _earthRallyRLIds then "
  .. "for i=1,#_earthRallyRLIds do local nid=_earthRallyRLIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end; "
  .. "_earthRallyRLIds=nil; _earthRallyRLMap=nil; _earthRallyRLTailId=nil end; "
  .. "if _earthRallyDeferredSerial and _earthRallyOrigSetMap then "
  .. "local s=_earthRallyDeferredSerial; _earthRallyDeferredSerial=nil; _earthRallyOrigSetMap(s) "
  .. "elseif mapmgr and mapmgr.requestMap then mapmgr.requestMap() end"

local RL_RESTORE_CMD =
  RL_RELEASE_CMD
  .. "; if _earthRallyOrigSetMap and mapmgr then mapmgr.setMap=_earthRallyOrigSetMap; _earthRallyOrigSetMap=nil end"

function M.new()
  local self = {}
  local id, state, age, track, cps, cpS, owned
  local label, className, pi, aggressionOffset, driveOffset
  local nextCp, prev, splits, finishTime, gap
  local hint, playerHint, driveTimer, speedTimer, respawnWait, staleCooldown, planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap, lastSentAgg, prevFwdSpeed, holding, assisted, logging
  local grace, stuckT, flipT, kick
  local crashes, replanSeq, rlAppends, rlRestarts, mapSwaps, lastDiag, lastS, lastSpeed, lastVLat, lastRoadDist
  local aggression = M.AGGRESSION
  local avoidCars = M.AVOID_CARS
  local racing = M.RACING
  local rubberBand = M.RUBBER_BAND
  local gripAssist = M.GRIP_ASSIST
  local aiParams = M.USE_AI_PARAMS
  local racingLine = M.RACING_LINE
  local lineMargin = M.LINE_MARGIN
  local boostAccel = M.BOOST_ACCEL
  local debugDraw = M.DEBUG_DRAW
  local params = {
    turnForceCoef = M.TURN_FORCE,
    edgeDist = M.EDGE_DIST,
    awarenessForceCoef = M.AWARENESS_FORCE,
    lookAheadKv = M.LOOK_AHEAD_KV,
    staticFrictionCoefMult = M.FRICTION_MULT,
  }

  local function reset()
    id, state, age, track, cps, cpS, owned = nil, 'none', 0, nil, nil, nil, true
    label, className, pi, aggressionOffset, driveOffset = nil, nil, nil, 0, 0
    nextCp, prev, splits, finishTime, gap = 1, nil, {}, nil, nil
    hint, playerHint, driveTimer, speedTimer, respawnWait, staleCooldown = nil, nil, 0, 0, 0, 0
    planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap, prevFwdSpeed, holding, assisted = nil, nil, nil, nil, nil, nil, false, nil, nil, false, false
    logging = false
    grace, stuckT, flipT, kick = 0, 0, 0, nil
    crashes, replanSeq, rlAppends, rlRestarts, mapSwaps, lastDiag, lastS, lastSpeed, lastVLat, lastRoadDist = 0, 0, 0, 0, 0, nil, 0, 0, 0, nil
  end
  reset()

  local function effectiveAggression()
    return math.max(M.AGGRESSION_MIN, math.min(M.AGGRESSION_MAX, aggression + (aggressionOffset or 0)))
  end

  local function paramsSnippet()
    if not aiParams then return '' end
    if racingLine then
      return string.format(
        'if ai.setParameters then ai.setParameters({edgeDist=%.2f, turnForceCoef=0, springForceIntegratorDispLim=0, awarenessForceCoef=%.2f, lookAheadKv=%.2f, staticFrictionCoefMult=%.2f}) end; ',
        params.edgeDist, params.awarenessForceCoef, params.lookAheadKv, params.staticFrictionCoefMult)
    end
    return string.format(
      'if ai.setParameters then ai.setParameters({edgeDist=%.2f, turnForceCoef=%.2f, springForceIntegratorDispLim=0.1, awarenessForceCoef=%.2f, lookAheadKv=%.2f, staticFrictionCoefMult=%.2f}) end; ',
      params.edgeDist, params.turnForceCoef, params.awarenessForceCoef, params.lookAheadKv, params.staticFrictionCoefMult)
  end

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

  -- Build an undirected adjacency table from BeamNG's single-sided map.nodes.links, keeping drivable
  -- forward edges (respecting oneWay / inNode).
  local function buildLinks(nodes)
    local adj = {}
    for id, n in pairs(nodes) do
      if n and n.links then
        for other, e in pairs(n.links) do
          if nodes[other] then
            local oneWay = type(e) == 'table' and e.oneWay
            local inNode = type(e) == 'table' and e.inNode or nil
            local driv = type(e) == 'table' and e.drivability or 1
            if driv > 0 then
              if not (oneWay and inNode ~= nil and inNode ~= id) then
                adj[id] = adj[id] or {}
                adj[id][#adj[id] + 1] = other
              end
              if not (oneWay and inNode ~= nil and inNode ~= other) then
                adj[other] = adj[other] or {}
                adj[other][#adj[other] + 1] = id
              end
            end
          end
        end
      end
    end
    return adj
  end

  -- Walk connected, drivable road-graph edges along the GPS route starting from the rival's current edge.
  -- Returns rawIds, chain, endS (or nil if the rival is off the graph / links are unavailable).
  local function walkGraph(a, nodes, mp, s, pos, dx, dy, speed)
    local n1, n2, roadDist = mp.findClosestRoad(vec3(pos.x, pos.y, pos.z))
    if not (n1 and nodes[n1]) or (roadDist and roadDist > M.ROAD_REACH_M) then return nil end
    local adj = buildLinks(nodes)
    if not (adj[n1] or (n2 and adj[n2])) then return nil end

    local function nodeProgress(id, h)
      local n = nodes[id]
      if not n then return nil end
      local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
      if not lat then return nil end
      return M.progress(track, { lat = lat, lon = lon }, h)
    end

    -- Pick the forward endpoint of the current edge so chain[1] is never behind the car.
    local cur, curS, walkHint
    for _, cand in ipairs({ n1, n2 or false }) do
      if cand and nodes[cand] then
        local cs, ci, cd = nodeProgress(cand, hint)
        local n = nodes[cand]
        local ahead = (not dx) or ((n.pos.x - pos.x) * dx + (n.pos.y - pos.y) * dy)
        if cs and cd <= M.ROAD_REACH_M and (not dx or ahead >= M.NODE_MIN_AHEAD_M or cs >= track.total) then
          if not cur or cs < curS then
            cur, curS, walkHint = cand, cs, ci
          end
        end
      end
    end
    if not cur then
      -- Both endpoints are behind NODE_MIN_AHEAD_M (e.g. very short edge): start from the further-along one.
      for _, cand in ipairs({ n1, n2 or false }) do
        if cand and nodes[cand] then
          local cs, ci, cd = nodeProgress(cand, hint)
          if cs and cd <= M.ROAD_REACH_M and (not cur or cs > curS) then
            cur, curS, walkHint = cand, cs, ci
          end
        end
      end
    end
    if not cur then return nil end

    local rawIds, chain, seen = { cur }, { string.format('%q', tostring(cur)) }, { [cur] = true }
    local endS = curS
    local maxSteps = 120
    for _ = 1, maxSteps do
      if endS - s >= M.CHAIN_SPAN_M or endS >= track.total then break end
      local nbrs = adj[cur]
      if not nbrs then break end
      local bestId, bestS, bestIdx, bestScore
      for _, nxt in ipairs(nbrs) do
        if not seen[nxt] then
          local ns, ni, nd = nodeProgress(nxt, walkHint)
          if ns and nd <= M.ROAD_REACH_M and ns > curS + 0.5 then
            -- Prefer staying dead-center on the GPS route; break ties by forward progress.
            local score = nd
            if not bestScore or score < bestScore - 0.5 or (math.abs(score - bestScore) <= 0.5 and ns > bestS) then
              bestId, bestS, bestIdx, bestScore = nxt, ns, ni, score
            end
          end
        end
      end
      if not bestId then break end
      seen[bestId] = true
      rawIds[#rawIds + 1] = bestId
      chain[#chain + 1] = string.format('%q', tostring(bestId))
      cur, curS, walkHint, endS = bestId, bestS, bestIdx, bestS
    end

    -- Drop any prefix nodes too close to (or behind) the car so it can never pass wp[1] before
    -- queueLuaCommand executes and trigger a U-turn.
    local leadM = math.max(M.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
    while #rawIds > 2 do
      local ns = nodeProgress(rawIds[1], hint)
      if ns and ns < s + leadM then
        table.remove(rawIds, 1)
        table.remove(chain, 1)
      else
        break
      end
    end
    if #rawIds < 2 then return nil end
    return rawIds, chain, endS
  end

  local function groundZ(a, x, y, fallback)
    local g = a.groundHeight and a.groundHeight(x, y)
    if type(g) == 'number' and g == g and math.abs(g) < math.huge then return g end
    return fallback
  end

  -- Returns true if (x, y) is on the collidable terrain block, false if past it ('land'), or nil if unknown/mock.
  local function onTerrain(a, x, y)
    if not (a.groundHeight and x and y) then return nil end
    local _, kind = a.groundHeight(x, y)
    if kind == 'terrain' then return true end
    if kind == 'land' then return false end
    return nil
  end

  local function terrainAt(a, distS)
    local pt = M.pointAt(track, distS)
    local x, y = a.toGame(pt.lat, pt.lon, 0)
    return onTerrain(a, x, y)
  end

  -- Ask BeamNG's built-in Dijkstra (map.getPath) for the main-road path from the rival's current forward
  -- node to the farthest reachable node along the GPS route (up to CHAIN_SPAN_M). Unlike 1-step greedy
  -- walking, Dijkstra never detours into dead-end scenic turnouts or pullouts inside corners.
  local function pathGraph(a, nodes, mp, s, pos, dx, dy, speed)
    if not mp.getPath then return nil end
    local n1, n2, roadDist = mp.findClosestRoad(vec3(pos.x, pos.y, pos.z))
    if not (n1 and nodes[n1]) or (roadDist and roadDist > M.ROAD_REACH_M) then return nil end

    local function nodeProgress(id, h)
      local n = nodes[id]
      if not n then return nil end
      local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
      if not lat then return nil end
      return M.progress(track, { lat = lat, lon = lon }, h)
    end

    local startId, startS
    for _, cand in ipairs({ n1, n2 or false }) do
      if cand and nodes[cand] then
        local cs, _, cd = nodeProgress(cand, hint)
        local n = nodes[cand]
        local ahead = (not dx) or ((n.pos.x - pos.x) * dx + (n.pos.y - pos.y) * dy)
        if cs and cd <= M.ROAD_REACH_M and (not dx or ahead >= M.NODE_MIN_AHEAD_M or cs >= track.total) then
          if not startId or cs < startS then startId, startS = cand, cs end
        end
      end
    end
    if not startId then
      for _, cand in ipairs({ n1, n2 or false }) do
        if cand and nodes[cand] then
          local cs, _, cd = nodeProgress(cand, hint)
          if cs and cd <= M.ROAD_REACH_M and (not startId or cs > startS) then startId, startS = cand, cs end
        end
      end
    end
    if not startId then return nil end

    local maxAt = math.min(track.total, s + M.CHAIN_SPAN_M)
    local minAt = math.min(track.total, s + 60)
    local at = maxAt
    while at >= minAt do
      local target = M.pointAt(track, at)
      local tx, ty = a.toGame(target.lat, target.lon, 0)
      if tx then
        local tz = groundZ(a, tx, ty, pos.z)
        local tn1, tn2, tDist = mp.findClosestRoad(vec3(tx, ty, tz))
        if tn1 and (not tDist or tDist <= M.ROAD_REACH_M) then
          local targetId, bestD
          for _, cand in ipairs({ tn1, tn2 or false }) do
            local n = cand and nodes[cand]
            if n and cand ~= startId then
              local d = math.sqrt((n.pos.x - tx) ^ 2 + (n.pos.y - ty) ^ 2)
              if not bestD or d < bestD then targetId, bestD = cand, d end
            end
          end
          if targetId then
            local ok, p = pcall(mp.getPath, startId, targetId, 0.5, 1e4)
            if ok and type(p) == 'table' and #p >= 2 then
              local rawIds, chain, valid = {}, {}, true
              local checkHint = hint
              for i = 1, #p do
                local id = p[i]
                if not ((type(id) == 'string' or type(id) == 'number') and nodes[id]) then
                  valid = false
                  break
                end
                local _, ni, nd = nodeProgress(id, checkHint)
                if nd and nd > 50 then
                  valid = false
                  break
                end
                if ni then checkHint = ni end
                rawIds[#rawIds + 1] = id
                chain[#chain + 1] = string.format('%q', tostring(id))
              end
              if valid and #rawIds >= 2 then
                local fullIds = {}
                for i = 1, #rawIds do fullIds[i] = rawIds[i] end
                local leadM = math.max(M.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
                while #rawIds > 2 do
                  local ns = nodeProgress(rawIds[1], hint)
                  if ns and ns < s + leadM then
                    table.remove(rawIds, 1)
                    table.remove(chain, 1)
                  else
                    break
                  end
                end
                local endS = nodeProgress(rawIds[#rawIds], hint) or at
                -- Near the finish, extend ~250 m past the finish node along continuing road edges
                -- so BeamNG's AI blasts straight through the finish line even at 200 km/h instead of braking early.
                if at >= track.total or endS >= track.total - 35 then
                  local adj = buildLinks(nodes)
                  local seen = {}
                  for i = 1, #rawIds do seen[rawIds[i]] = true end
                  local cur = rawIds[#rawIds]
                  local prevN = nodes[rawIds[#rawIds - 1]]
                  local curN = nodes[cur]
                  local fdx, fdy = normalize(curN.pos.x - prevN.pos.x, curN.pos.y - prevN.pos.y)
                  local extra = 0
                  for _ = 1, 15 do
                    if extra >= 250 then break end
                    local nbrs = adj[cur]
                    if not nbrs then break end
                    local bestNext, bestDot, bestLen
                    for _, nxt in ipairs(nbrs) do
                      if not seen[nxt] and nodes[nxt] then
                        local nx, ny = nodes[nxt].pos.x - curN.pos.x, nodes[nxt].pos.y - curN.pos.y
                        local len = math.sqrt(nx * nx + ny * ny)
                        if len > 1 then
                          local dot = (nx / len) * fdx + (ny / len) * fdy
                          if dot > 0.3 and (not bestDot or dot > bestDot) then
                            bestNext, bestDot, bestLen = nxt, dot, len
                          end
                        end
                      end
                    end
                    if not bestNext then break end
                    seen[bestNext] = true
                    rawIds[#rawIds + 1] = bestNext
                    fullIds[#fullIds + 1] = bestNext
                    chain[#chain + 1] = string.format('%q', tostring(bestNext))
                    local nxtN = nodes[bestNext]
                    fdx, fdy = normalize(nxtN.pos.x - curN.pos.x, nxtN.pos.y - curN.pos.y)
                    cur, curN, extra = bestNext, nxtN, extra + bestLen
                  end
                  endS = math.max(endS, track.total)
                end
                return rawIds, chain, endS, fullIds
              end
            end
          end
        end
      end
      if at == minAt then break end
      at = math.max(minAt, at - 40)
    end
    return nil
  end

  -- Send the AI a chain of road nodes along the route, so it plans a whole stretch instead of one target.
  -- Prefers BeamNG's map.getPath (Dijkstra on the main road, immune to dead-end turnouts), falls back to
  -- connected edge walking and then route sampling when the rival is off the graph.
  local function steer(a, obj, s, pos, speed, cap, playerSpeed)
    local horizon = math.max(M.REPLAN_BELOW_M, (speed or 0) * 6)
    local activeEnd = (racingLine and rlCommittedEndS) or planEnd
    local needReplan = not activeEnd or (planEnd and planEnd < track.total and activeEnd - s <= horizon) or (not planEnd)
    local src, nodeCount = 'keep', 0
    local rlAppendPts = nil
    local rlDoRestart = false
    if needReplan then
      local mp = rawget(_G, 'map')
      if not (mp and mp.getMap and mp.findClosestRoad) then return end
      local nodes = mp.getMap().nodes
      local dx, dy = direction(a, track, s)
      local rawIds, chain, endS, fullIds = pathGraph(a, nodes, mp, s, pos, dx, dy, speed)
      if rawIds then
        src = 'getPath'
      else
        rawIds, chain, endS = walkGraph(a, nodes, mp, s, pos, dx, dy, speed)
        if rawIds then src = 'walk' end
      end
      if not rawIds then
        src = 'sample'
        chain, rawIds, endS = {}, {}, nil
        local seen = {}
        for k = 1, M.CHAIN_COUNT do
          local at = math.min(track.total, s + k * M.CHAIN_STEP_M)
          local target = M.pointAt(track, at)
          local x, y = a.toGame(target.lat, target.lon, 0)
          if not x then break end
          local n1, n2, roadDist = mp.findClosestRoad(vec3(x, y, groundZ(a, x, y, pos.z)))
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
      end
      nodeCount = #chain
      if #chain == 0 then
        if M.DEBUG_LOG and logging and log then
          log('I', 'earthRally', string.format(
            'rival: gap=%+.0f pSpd=%.1f rSpd=%.1f cap=%s runway=0 nodes=0 src=%s replan=fail',
            gap or 0, playerSpeed or 0, speed or 0, cap and string.format('%.1f', cap) or 'off', src))
        end
        return
      end
      if lastTail and rawIds[#rawIds] == lastTail then
        needReplan = false
      end
      planEnd = endS
      lastRawIds = rawIds
      lastChain = table.concat(chain, ',')
      lastTail = rawIds[#rawIds]
      local rlIds = fullIds or rawIds
      if racingLine and src ~= 'sample' and #rlIds >= 2 then
        local carW = raceline.DEFAULT_CAR_WIDTH
        if obj.getInitialWidth then
          local okW, w = pcall(obj.getInitialWidth, obj)
          if okW and type(w) == 'number' and w > 0.5 and w < 5 then carW = w end
        end
        local startLead = math.max(15, (speed or 0) * 0.45)
        local atFinish = endS and endS >= track.total - 20
        local extending = (not rlForceStart) and rlCommitted and #rlCommitted >= 2 and rlCommittedEndS and rlCommittedEndS > s + startLead
        if extending then
          local tail = rlCommitted[#rlCommitted]
          local prevTail = rlCommitted[#rlCommitted - 1]
          local rl = raceline.solve(rlIds, nodes, pos, {
            carWidth = carW,
            safetyMargin = lineMargin,
            pinStart = { x = tail.x, y = tail.y, prevX = prevTail.x, prevY = prevTail.y },
            groundZ = function(gx, gy, fz) return groundZ(a, gx, gy, fz) end,
          })
          if rl and rl.points and #rl.points >= 2 then
            local commitCut
            if atFinish then
              commitCut = rl.totalLen
            elseif rl.totalLen >= M.RL_RESERVE_M + 30 then
              commitCut = rl.totalLen - M.RL_RESERVE_M
            elseif rlCommittedEndS - s < 160 then
              commitCut = math.max(rl.totalLen - 35, 30)
            else
              commitCut = 0
            end
            local tx, ty = normalize(tail.x - prevTail.x, tail.y - prevTail.y)
            local app = {}
            local firstOk = false
            for i = 2, #rl.points do
              local pt = rl.points[i]
              if pt.s >= 3.0 and pt.s <= commitCut then
                -- Never append a station behind the committed tail (guards against backward zig-zag seams).
                if not firstOk and tx then
                  local fwd = (pt.x - tail.x) * tx + (pt.y - tail.y) * ty
                  if fwd <= 2.0 then
                    pt = nil
                  else
                    firstOk = true
                  end
                end
                if pt then
                  local entry = { x = pt.x, y = pt.y, z = pt.z, r = pt.r, s = rlCommittedEndS + pt.s }
                  rlCommitted[#rlCommitted + 1] = entry
                  app[#app + 1] = entry
                end
              end
            end
            if #app >= 1 then
              rlAppendPts = app
              rlCommittedEndS = rlCommitted[#rlCommitted].s
              rlAppends = rlAppends + 1
            end
          end
        else
          local rl = raceline.solve(rlIds, nodes, pos, {
            carWidth = carW,
            safetyMargin = lineMargin,
            groundZ = function(gx, gy, fz) return groundZ(a, gx, gy, fz) end,
          })
          if rl and rl.points and #rl.points >= 4 then
            local commitCut = atFinish and rl.totalLen
              or math.max(rl.totalLen - M.RL_RESERVE_M, startLead + 80)
            local fresh = {}
            for i = 1, #rl.points do
              local pt = rl.points[i]
              if pt.s >= startLead and pt.s <= commitCut then
                fresh[#fresh + 1] = { x = pt.x, y = pt.y, z = pt.z, r = pt.r, s = s + pt.s }
              end
            end
            if #fresh >= 3 then
              rlCommitted = fresh
              rlCommittedEndS = fresh[#fresh].s
              rlForceStart = false
              rlDoRestart = true
              rlRestarts = rlRestarts + 1
            else
              rlCommitted, rlCommittedEndS = nil, nil
            end
          else
            rlCommitted, rlCommittedEndS = nil, nil
          end
        end
        -- Prune old committed stations well behind the car so the table stays compact.
        if rlCommitted then
          while #rlCommitted > 6 and rlCommitted[1].s < s - 20 do
            table.remove(rlCommitted, 1)
          end
        end
      elseif not racingLine then
        rlCommitted, rlCommittedEndS, rlForceStart = nil, nil, false
      end
    elseif lastRawIds and #lastRawIds > 2 then
      -- Trim passed prefix nodes before sending the heartbeat, so if a mapmgr.mapData reload
      -- (_earthRallyMap ~= md) restarts driveUsingPath, wp[1] is never behind the car.
      local mp = rawget(_G, 'map')
      local nodes = mp and mp.getMap and mp.getMap().nodes
      if nodes then
        local leadM = math.max(M.NODE_MIN_AHEAD_M, (speed or 0) * 1.0)
        local trimmed = false
        while #lastRawIds > 2 do
          local n = nodes[lastRawIds[1]]
          if not n then break end
          local lat, lon = a.toGeo(n.pos.x, n.pos.y, n.pos.z or 0)
          if not lat then break end
          local ns = M.progress(track, { lat = lat, lon = lon }, hint)
          if ns and ns < s + leadM then
            table.remove(lastRawIds, 1)
            trimmed = true
          else
            break
          end
        end
        if trimmed then
          local rebuilt = {}
          for i = 1, #lastRawIds do rebuilt[i] = string.format('%q', tostring(lastRawIds[i])) end
          lastChain = table.concat(rebuilt, ',')
        end
      end
      if rlCommitted then
        while #rlCommitted > 6 and rlCommitted[1].s < s - 20 do
          table.remove(rlCommitted, 1)
        end
      end
    end
    if not lastChain then return end
    local tailV = M.tailSpeed(track, planEnd or s)
    local effRunway = ((racingLine and rlCommittedEndS) or planEnd or s) - s
    if needReplan then
      replanSeq = replanSeq + 1
      lastDiag = { runway = effRunway, tailV = tailV, src = src, replanSeq = replanSeq,
        rlAppends = rlAppends, rlRestarts = rlRestarts, mapSwaps = mapSwaps }
    elseif lastDiag then
      lastDiag.runway = effRunway
      lastDiag.tailV = tailV
      lastDiag.rlAppends = rlAppends
      lastDiag.rlRestarts = rlRestarts
      lastDiag.mapSwaps = mapSwaps
    else
      lastDiag = { runway = effRunway, tailV = tailV, src = src, replanSeq = replanSeq,
        rlAppends = rlAppends, rlRestarts = rlRestarts, mapSwaps = mapSwaps }
    end
    if M.DEBUG_LOG and logging and log then
      log('I', 'earthRally', string.format(
        'rival: gap=%+.0f pSpd=%.1f rSpd=%.1f cap=%s tailV=%.0f runway=%.0f nodes=%d src=%s replan=%s rl=%s app=%d rst=%d swap=%d',
        gap or 0, playerSpeed or 0, speed or 0, cap and string.format('%.1f', cap) or 'off',
        tailV, effRunway, nodeCount, src, tostring(needReplan), tostring(rlCommitted ~= nil), rlAppends, rlRestarts, mapSwaps))
    end
    if needReplan then lastSpeedCap = cap end
    local targetSpeed = cap or M.UNLIMITED_SPEED
    local rbMode = rubberBand and 'rubberBand' or 'off'
    local effAgg = rubberBand and effectiveAggression() or M.scheduledAggression(effectiveAggression(), M.curvatureAhead(track, s, speed))
    local paramsArg = paramsSnippet()
    local dbgArg = debugDraw ~= 'off' and (debugDrawSnippet(debugDraw) .. '; ') or ''
    if racingLine and rlCommitted and #rlCommitted >= 3 then
      local startLead = math.max(15, (speed or 0) * 0.45)
      local restartSlice = {}
      for i = 1, #rlCommitted do
        if rlCommitted[i].s >= s + startLead or (#rlCommitted - i < 3) then
          restartSlice[#restartSlice + 1] = rlCommitted[i]
        end
      end
      if #restartSlice >= 3 then
        local function packPts(list)
          local flat = {}
          for i = 1, #list do
            local pt = list[i]
            flat[#flat + 1] = string.format('%.2f,%.2f,%.2f,%.2f', pt.x, pt.y, pt.z, pt.r)
          end
          return table.concat(flat, ',')
        end
        local fullStr = packPts(restartSlice)
        local appStr = rlAppendPts and packPts(rlAppendPts) or ''
        command(obj, string.format(
          "if not _earthRallyOrigSetMap and mapmgr and mapmgr.setMap then "
            .. "_earthRallyOrigSetMap=mapmgr.setMap; "
            .. "mapmgr.setMap=function(serial) "
            .. "if _earthRallyRLHold and mapmgr.mapData and mapmgr.mapData.graph then _earthRallyDeferredSerial=serial; return end; "
            .. "_earthRallyDeferredSerial=nil; return _earthRallyOrigSetMap(serial) end end; "
            .. "local md=mapmgr and mapmgr.mapData; "
            .. "if not (md and md.graph) then _earthRallyRLHold=false; if mapmgr and mapmgr.requestMap then mapmgr.requestMap() end "
            .. "elseif (not %s) and ai.mode=='manual' and _earthRallyMap==md and _earthRallyRLMap==md and _earthRallyRLTailId then "
            .. "_earthRallyRLHold=true; "
            .. "local apts={%s}; if #apts>=4 then "
            .. "_earthRallyRLSeq=(_earthRallyRLSeq or 0)+1; local pfx='__erl'.._earthRallyRLSeq..'_'; "
            .. "local suf={_earthRallyRLTailId}; local prevId,prevP,prevR=_earthRallyRLTailId,_earthRallyRLTailPos,_earthRallyRLTailRad; "
            .. "for i=1,#apts,4 do local k=(i+3)/4; local nid=pfx..k; "
            .. "local p=vec3(apts[i],apts[i+1],apts[i+2]); local r=apts[i+3]; "
            .. "md:setPointPositionRadius(nid,p,r); "
            .. "local d=p:distance(prevP); if d<0.1 then d=0.1 end; "
            .. "md:uniEdge(prevId,nid,d,1,200,nil,false,false,prevP,prevR,p,r); "
            .. "suf[#suf+1]=nid; _earthRallyRLIds[#_earthRallyRLIds+1]=nid; prevId,prevP,prevR=nid,p,r end; "
            .. "_earthRallyRLTailId, _earthRallyRLTailPos, _earthRallyRLTailRad = prevId, prevP, prevR; "
            .. "ai.setPath(suf) end "
            .. "else "
            .. "local oldIds=(_earthRallyRLMap==md) and _earthRallyRLIds or nil; "
            .. "_earthRallyRLSeq=(_earthRallyRLSeq or 0)+1; local pfx='__erl'.._earthRallyRLSeq..'_'; "
            .. "local pts={%s}; local ids={}; local prevId,prevP,prevR; "
            .. "for i=1,#pts,4 do local k=(i+3)/4; local nid=pfx..k; "
            .. "local p=vec3(pts[i],pts[i+1],pts[i+2]); local r=pts[i+3]; "
            .. "md:setPointPositionRadius(nid,p,r); ids[k]=nid; "
            .. "if prevId then local d=p:distance(prevP); if d<0.1 then d=0.1 end; "
            .. "md:uniEdge(prevId,nid,d,1,200,nil,false,false,prevP,prevR,p,r) end; "
            .. "prevId,prevP,prevR=nid,p,r end; "
            .. "_earthRallyRLHold=true; "
            .. "ai.driveUsingPath{path=ids, driveInLane='off', avoidCars='%s', aggression=%.2f, routeSpeedMode='limit', routeSpeed=%.2f, turnForceCoef=0, springForceIntegratorDispLim=0}; "
            .. "ai.setAggression(%.2f); "
            .. "if ai.setAggressionMode then ai.setAggressionMode('%s') end; "
            .. "%s"
            .. "if ai.setParameters then ai.setParameters({turnForceCoef=0, springForceIntegratorDispLim=0}) end; "
            .. "%s"
            .. "if ai.setRacing then ai.setRacing(%s) end; "
            .. "if oldIds then for i=1,#oldIds do local nid=oldIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end end; "
            .. "_earthRallyRLIds=ids; _earthRallyRLMap=md; _earthRallyRLTailId=prevId; _earthRallyRLTailPos=prevP; _earthRallyRLTailRad=prevR; _earthRallyMap=md end",
          rlDoRestart and 'true' or 'false', appStr, fullStr,
          avoidCars and 'on' or 'off', effAgg, targetSpeed,
          effAgg, rbMode, paramsArg, dbgArg, racing and 'true' or 'false'))
        return
      end
    end
    command(obj, string.format(
      "if _earthRallyRLHold then " .. RL_RELEASE_CMD .. " end; "
        .. "local md=mapmgr and mapmgr.mapData; local wp={%s}; local ok=md and md.graph~=nil; "
        .. "if ok then for i=1,#wp do if not md.graph[wp[i]] then ok=false break end end end; "
        .. "if not ok then if md and md.graph and _earthRallyMap==md then "
        .. "obj:queueGameEngineLua('if earthRally_main and earthRally_main.onRivalStalePath then earthRally_main.onRivalStalePath(%s) end') "
        .. "elseif mapmgr and mapmgr.requestMap then mapmgr.requestMap() end "
        .. "elseif %s or ai.mode~='manual' or _earthRallyMap~=md then "
        .. "ai.driveUsingPath{wpTargetList=wp, wpSpeeds={[wp[#wp]]=%.1f}, driveInLane='off', avoidCars='%s', aggression=%.2f, routeSpeedMode='limit', routeSpeed=%.2f}; "
        .. "ai.setAggression(%.2f); "
        .. "if ai.setAggressionMode then ai.setAggressionMode('%s') end; "
        .. "%s"
        .. "%s"
        .. "if ai.setRacing then ai.setRacing(%s) end; "
        .. "if _earthRallyRLMap==md and _earthRallyRLIds then "
        .. "for i=1,#_earthRallyRLIds do local nid=_earthRallyRLIds[i]; md.graph[nid]=nil; md.positions[nid]=nil; md.radius[nid]=nil end; "
        .. "_earthRallyRLIds=nil; _earthRallyRLMap=nil; _earthRallyRLTailId=nil end; _earthRallyMap=md end",
      lastChain, tostring(id or ''), needReplan and 'true' or 'false', tailV, avoidCars and 'on' or 'off', effAgg, targetSpeed,
      effAgg, rbMode, paramsArg, dbgArg, racing and 'true' or 'false'))
  end

  local function applySpeed(obj, cap)
    local changed = (cap == nil) ~= (lastSpeedCap == nil)
      or (cap and lastSpeedCap and math.abs(cap - lastSpeedCap) >= 0.5)
    if not changed then return end
    lastSpeedCap = cap
    command(obj, speedSnippet(cap))
  end

  local function applyAggression(obj, s, speed)
    if rubberBand then return end
    local target = M.scheduledAggression(effectiveAggression(), M.curvatureAhead(track, s, speed))
    if lastSentAgg and math.abs(target - lastSentAgg) < 0.02 then return end
    lastSentAgg = target
    command(obj, string.format('ai.setAggression(%.2f)', target))
  end

  local function applyGripAssist(obj, dtSim)
    if not gripAssist or dtSim <= 0 or dtSim > 0.1 then return end
    if not (obj.getVelocity and obj.getDirectionVector and obj.getDirectionVectorUp and obj.applyClusterVelocityScaleAdd) then return end
    local vel = obj:getVelocity()
    local up = obj:getDirectionVectorUp()
    local fwd = obj:getDirectionVector()
    if not (vel and up and fwd) or up.z < 0.7 or vel.z < -8 then return end
    local speed2 = vel.x * vel.x + vel.y * vel.y + vel.z * vel.z
    if speed2 < 100 then return end -- below 10 m/s
    local aDown = math.min(M.DOWNFORCE_MAX, M.DOWNFORCE_COEF * speed2)
    local dvx = -up.x * aDown * dtSim
    local dvy = -up.y * aDown * dtSim
    local dvz = -up.z * aDown * dtSim
    local rx = fwd.y * up.z - fwd.z * up.y
    local ry = fwd.z * up.x - fwd.x * up.z
    local rz = fwd.x * up.y - fwd.y * up.x
    local rl = math.sqrt(rx * rx + ry * ry + rz * rz)
    if rl > 1e-4 then
      rx, ry, rz = rx / rl, ry / rl, rz / rl
      local vLat = vel.x * rx + vel.y * ry + vel.z * rz
      if math.abs(vLat) > M.SLIP_DEADZONE then
        local excess = vLat > 0 and (vLat - M.SLIP_DEADZONE) or (vLat + M.SLIP_DEADZONE)
        local damp = -excess * math.min(0.5, M.SLIP_DAMP * dtSim)
        dvx, dvy, dvz = dvx + rx * damp, dvy + ry * damp, dvz + rz * damp
      end
    end
    pcall(obj.applyClusterVelocityScaleAdd, obj, -1, 1, dvx, dvy, dvz)
  end

  -- Subtle straight-line / corner-exit acceleration boost (~10-15% power handicap).
  -- Only applies while upright, aligned (low slip), accelerating (never while braking), and under any active speed cap.
  local function applyBoost(obj, dtSim, cap)
    if (boostAccel or 0) <= 0 or dtSim <= 0 or dtSim > 0.1 then prevFwdSpeed = nil return end
    if not (obj.getVelocity and obj.getDirectionVector and obj.getDirectionVectorUp and obj.applyClusterVelocityScaleAdd) then return end
    local vel = obj:getVelocity()
    local up = obj:getDirectionVectorUp()
    local fwd = obj:getDirectionVector()
    if not (vel and up and fwd) or up.z < 0.7 or vel.z < -8 then prevFwdSpeed = nil return end
    local vFwd = vel.x * fwd.x + vel.y * fwd.y + vel.z * fwd.z
    local was = prevFwdSpeed
    prevFwdSpeed = vFwd
    if not was or vFwd < 5 or vFwd < was - 0.05 then return end
    if cap and vFwd >= cap - 1 then return end
    local rx = fwd.y * up.z - fwd.z * up.y
    local ry = fwd.z * up.x - fwd.x * up.z
    local rz = fwd.x * up.y - fwd.y * up.x
    local rl = math.sqrt(rx * rx + ry * ry + rz * rz)
    if rl > 1e-4 then
      local vLat = (vel.x * rx + vel.y * ry + vel.z * rz) / rl
      if math.abs(vLat) > 2.5 then return end
    end
    local dv = boostAccel * dtSim
    pcall(obj.applyClusterVelocityScaleAdd, obj, -1, 1, fwd.x * dv, fwd.y * dv, fwd.z * dv)
  end

  local function hold(obj)
    holding, planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap, prevFwdSpeed = true, nil, nil, nil, nil, nil, nil, false, nil, nil
    command(obj, "ai.setMode('stop')")
  end

  -- Put the vehicle back on the route at targetS, upright and moving at launchSpeed, with skipped
  -- checkpoints counted as passed. Used when far behind, stuck or flipped.
  local function respawn(a, obj, targetS, speed, runTime)
    local s = math.max(0, math.min(track.total, targetS))
    local pt = M.pointAt(track, s)
    local x, y = a.toGame(pt.lat, pt.lon, 0)
    local dx, dy = direction(a, track, s)
    local teleporter = rawget(_G, 'spawn')
    if not (x and dx and teleporter and teleporter.safeTeleport) then return end
    local ground, kind
    if a.groundHeight then ground, kind = a.groundHeight(x, y) end
    if not (type(ground) == 'number' and ground == ground and math.abs(ground) < math.huge) then return end
    if kind and kind ~= 'terrain' then return end
    local ok = pcall(teleporter.safeTeleport, obj, vec3(x, y, ground + 1),
      quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
    if not ok then return end
    -- Launch once the reset has settled, alongside the first steer command, capped so a corner respawn is safe.
    local launchV = owned and math.min(M.RESPAWN_MAX_SPEED, math.max(0, tonumber(speed) or 0)) or 0
    kick = launchV > 1 and { x = dx * launchV, y = dy * launchV, speed = launchV } or nil
    prev, planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap, assisted, holding = nil, nil, nil, nil, nil, nil, nil, false, nil, true, false
    driveTimer, speedTimer, respawnWait, grace, stuckT, flipT = 0, 0, M.RESPAWN_SETTLE_S, M.GRACE_S, 0, 0
    if owned then
      while cps[nextCp] and cpS[nextCp] <= s do
        splits[nextCp] = runTime
        nextCp = nextCp + 1
      end
      if not cps[nextCp] then finishTime, state = runTime, 'finished' end
    end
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

  function self.spawn(a, playerVeh, stage, trackIn, playerPose, spec)
    self.despawn()
    track, cps = trackIn, stage.checkpoints
    local s = M.progress(track, playerPose)
    local dx, dy
    if s then dx, dy = direction(a, track, s) end
    if not dx then reset() return false, 'Route geometry is unavailable.' end
    cpS = {}
    for i, cp in ipairs(cps) do cpS[i] = M.progress(track, cp) end
    local slot = (spec and spec.slot) or 1
    local pos = playerVeh:getPosition()
    local at = vec3(pos.x + dx * M.SPAWN_AHEAD_M * slot, pos.y + dy * M.SPAWN_AHEAD_M * slot, pos.z + 0.3)
    local sdx, sdy = dx, dy
    if slot > 1 then
      local gridS = math.min(track.total, s + M.SPAWN_AHEAD_M * slot)
      local pt = M.pointAt(track, gridS)
      local gx, gy = a.toGame(pt.lat, pt.lon, 0)
      local gdx, gdy = direction(a, track, gridS)
      if gx and gdx then
        local gz = groundZ(a, gx, gy, pos.z)
        at = vec3(gx, gy, gz + 0.5)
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
    id, state, age, owned = obj:getID(), 'spawned', 0, true
    label = (spec and spec.label) or model or 'Rival'
    className = spec and spec.className or nil
    pi = spec and spec.pi or nil
    aggressionOffset = (spec and spec.aggressionOffset) or 0
    driveOffset = (spec and spec.driveOffset) or 0
    return true
  end

  -- Attach the AI driver directly to an existing vehicle (e.g. the player's car in Watch AI mode).
  -- Never deletes the vehicle on despawn, and skips lead-pacing / ahead-holds since the player streams the world.
  function self.attach(a, veh, stage, trackIn)
    self.despawn()
    if not (veh and veh.getID and trackIn and stage and stage.checkpoints) then
      return false, 'Could not attach AI to vehicle.'
    end
    track, cps = trackIn, stage.checkpoints
    cpS = {}
    for i, cp in ipairs(cps) do cpS[i] = M.progress(track, cp) end
    id, state, age, owned = veh:getID(), 'held', 0, false
    return true
  end

  function self.isReady() return state == 'held' end

  -- dtReal / dtSim: frame times; playerPose: the player's pose; runTime: the run clock before this frame.
  function self.update(a, dtReal, dtSim, playerPose, runTime)
    if state == 'none' or state == 'lost' then return true end
    local obj = object()
    if not obj then
      state, gap = 'lost', nil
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
      if a.rebasing() then prev, planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap = nil, nil, nil, nil, nil, nil, nil, false, nil end
      return true
    end
    local pos = obj:getPosition()
    local lat, lon = a.toGeo(pos.x, pos.y, pos.z)
    if not lat then return true end
    local here = { lat = lat, lon = lon }
    local s, index, roadDist = M.progress(track, here, hint)
    hint = index
    lastS = s or lastS
    lastRoadDist = roadDist
    local vel = obj.getVelocity and obj:getVelocity()
    local rivalSpeed = vel and math.sqrt(vel.x ^ 2 + vel.y ^ 2 + vel.z ^ 2) or 0
    lastSpeed = rivalSpeed
    if vel and obj.getDirectionVector and obj.getDirectionVectorUp then
      local fwd, up = obj:getDirectionVector(), obj:getDirectionVectorUp()
      if fwd and up then
        local rx = fwd.y * up.z - fwd.z * up.y
        local ry = fwd.z * up.x - fwd.x * up.z
        local rz = fwd.x * up.y - fwd.y * up.x
        local rl = math.sqrt(rx * rx + ry * ry + rz * rz)
        lastVLat = rl > 1e-4 and ((vel.x * rx + vel.y * ry + vel.z * rz) / rl) or 0
      end
    end
    local playerS, pIndex
    if owned then
      playerS, pIndex = M.progress(track, playerPose, playerHint)
      playerHint = pIndex
      gap = playerS and s and s - playerS or nil
    else
      playerS = s
      gap = s and 0 or nil
    end
    if owned and prev then
      local t = 0
      while cps[nextCp] do
        local hit = stages.entry(prev, here, cps[nextCp], t)
        if not hit then break end
        t = hit
        splits[nextCp] = runTime + dtSim * hit
        nextCp = nextCp + 1
        if not cps[nextCp] then
          finishTime, state = splits[nextCp - 1], 'finished'
          if M.DEBUG_LOG and logging and log then
            log('I', 'earthRally', string.format('rival: race end (finished in %.2f s)', finishTime))
          end
          logging = false
          hold(obj)
          return true
        end
      end
    end
    prev = here
    if not gap then return true end
    local stepReal = math.max(0, dtReal or 0)
    if staleCooldown > 0 then staleCooldown = math.max(0, staleCooldown - stepReal) end
    if respawnWait > 0 then
      respawnWait = math.max(0, respawnWait - stepReal)
      if respawnWait > 0 then return true end
      command(obj, racingLine and RL_RELEASE_CMD or 'mapmgr.requestMap()')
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
    else
      local rivalOnTerrain = owned and onTerrain(a, pos.x, pos.y)
      local offBehind = owned and gap < 0 and (rivalOnTerrain == false or gap < -M.MAX_BEHIND_M)
      local crashed = stuckOrFlipped(obj, dtSim)
      if crashed then crashes = crashes + 1 end
      if offBehind or crashed then
        local targetS = owned and math.max(0, playerS - M.RESPAWN_BEHIND_M) or math.max(0, s - 15)
        respawn(a, obj, targetS, owned and playerPose.speed or 0, runTime)
        return true
      end
    end
    local cap = nil
    if owned then
      local holdProbe = nil
      if gap > 0 then holdProbe = terrainAt(a, math.min(track.total, s + M.EDGE_HOLD_M)) end
      if holding then
        local resumeProbe = nil
        if gap > 0 then resumeProbe = terrainAt(a, math.min(track.total, s + M.EDGE_RESUME_M)) end
        if (resumeProbe == false) or gap > M.RESUME_AHEAD_M then
          return true
        end
        holding = false
        grace = M.GRACE_S
        driveTimer = M.DRIVE_INTERVAL_S
      elseif (holdProbe == false) or (gap > M.HOLD_AHEAD_M) then
        hold(obj)
        return true
      end
      cap = M.paceSpeed(gap, playerPose.speed)
    end
    applyGripAssist(obj, dtSim)
    applyBoost(obj, dtSim, cap)
    driveTimer = driveTimer + stepReal
    speedTimer = speedTimer + stepReal
    if driveTimer >= M.DRIVE_INTERVAL_S then
      driveTimer = 0
      speedTimer = 0
      steer(a, obj, s, pos, rivalSpeed, cap, playerPose and playerPose.speed or rivalSpeed)
      applySpeed(obj, cap)
      applyAggression(obj, s, rivalSpeed)
    elseif speedTimer >= M.SPEED_INTERVAL_S then
      speedTimer = 0
      applySpeed(obj, cap)
      applyAggression(obj, s, rivalSpeed)
    end
    return true
  end

  function self.go()
    local obj = object()
    if state ~= 'held' or not obj then return false, 'The rival is not ready.' end
    if owned then
      local ok, why = freeze(obj, false)
      if not ok then return false, why end
    end
    local startTimer = math.max(0, M.DRIVE_INTERVAL_S - (driveOffset or 0))
    state, driveTimer, speedTimer, respawnWait, prev, grace = 'racing', startTimer, 0, 0, nil, M.GRACE_S
    planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap, lastSentAgg, prevFwdSpeed = nil, nil, nil, nil, nil, nil, false, nil, nil, nil
    logging = M.DEBUG_LOG
    if logging and log then
      log('I', 'earthRally', string.format(
        'rival: race start (aggression=%.2f avoidCars=%s racing=%s rubberBand=%s gripAssist=%s owned=%s)',
        effectiveAggression(), avoidCars and 'on' or 'off', tostring(racing), tostring(rubberBand), tostring(gripAssist), tostring(owned)))
    end
    command(obj, 'mapmgr.requestMap()')
    if debugDraw ~= 'off' then command(obj, debugDrawSnippet(debugDraw)) end
    return true
  end

  -- How hard the AI drives (0.3 to 2.0); applies to the running rival at once.
  function self.setAggression(value)
    value = tonumber(value)
    if not value or value ~= value then return false, 'Invalid aggression.' end
    aggression = math.max(M.AGGRESSION_MIN, math.min(M.AGGRESSION_MAX, value))
    lastSentAgg = nil
    local obj = object()
    if obj and state == 'racing' and not holding then
      local target = rubberBand and effectiveAggression() or M.scheduledAggression(effectiveAggression(), M.curvatureAhead(track, lastS, lastSpeed))
      lastSentAgg = target
      command(obj, string.format('ai.setAggression(%.2f)', target))
    end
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

  -- Whether BeamNG's AI rubber-banding aggression mode is enabled; applies to the running rival at once.
  function self.setRubberBand(value)
    if type(value) ~= 'boolean' then return false, 'Invalid rubber-band setting.' end
    rubberBand = value
    local obj = object()
    if obj and state == 'racing' and not holding then
      local mode = rubberBand and 'rubberBand' or 'off'
      command(obj, string.format("if ai.setAggressionMode then ai.setAggressionMode('%s') end", mode))
    end
    return true
  end

  -- Whether subtle downforce + lateral-slip damping assist is applied to the rival.
  function self.setGripAssist(value)
    if type(value) ~= 'boolean' then return false, 'Invalid grip-assist setting.' end
    gripAssist = value
    return true
  end

  -- Whether BeamNG's raceAiParameters tuning is applied.
  function self.setAiParams(value)
    if type(value) ~= 'boolean' then return false, 'Invalid AI-params setting.' end
    aiParams = value
    local obj = object()
    if obj and state == 'racing' and not holding then
      if aiParams then
        command(obj, paramsSnippet())
      elseif racingLine then
        command(obj, 'if ai.setParameters then ai.setParameters({edgeDist=0, turnForceCoef=0, springForceIntegratorDispLim=0, awarenessForceCoef=0.25, lookAheadKv=0.6, staticFrictionCoefMult=0.95}) end')
      else
        command(obj, 'if ai.setParameters then ai.setParameters({edgeDist=0, turnForceCoef=2, springForceIntegratorDispLim=0.1, awarenessForceCoef=0.25, lookAheadKv=0.6, staticFrictionCoefMult=0.95}) end')
      end
    end
    return true
  end

  -- Whether the online 450 m minimum-curvature racing-line solver is enabled.
  function self.setRacingLine(value)
    if type(value) ~= 'boolean' then return false, 'Invalid racing-line setting.' end
    racingLine = value
    planEnd, lastTail, rlCommitted, rlCommittedEndS, rlForceStart = nil, nil, nil, nil, true
    local obj = object()
    if obj and state == 'racing' and not holding then
      if not racingLine then
        local tf = aiParams and params.turnForceCoef or 2.0
        command(obj, RL_RELEASE_CMD .. string.format('; if ai.setParameters then ai.setParameters({turnForceCoef=%.2f, springForceIntegratorDispLim=0.1}) end', tf))
      end
      driveTimer = M.DRIVE_INTERVAL_S
    end
    return true
  end

  -- Live tuning for individual ai.setParameters keys, boostAccel, and lineMargin.
  function self.setParam(name, value)
    local lim = PARAM_LIMITS[name]
    if not lim then return false, 'Unknown AI parameter.' end
    value = tonumber(value)
    if not value or value ~= value then return false, 'Invalid parameter value.' end
    value = math.max(lim[1], math.min(lim[2], value))
    if name == 'boostAccel' then
      boostAccel = value
      return true
    end
    if name == 'lineMargin' then
      lineMargin = value
      if racingLine then
        planEnd, lastTail, rlCommitted, rlCommittedEndS, rlForceStart = nil, nil, nil, nil, true
        if state == 'racing' and not holding then driveTimer = M.DRIVE_INTERVAL_S end
      end
      return true
    end
    params[name] = value
    local reenabled = not aiParams
    if reenabled then aiParams = true end
    local obj = object()
    if obj and state == 'racing' and not holding then
      if racingLine and name == 'turnForceCoef' then
        return true
      end
      if reenabled then
        command(obj, paramsSnippet())
      else
        command(obj, string.format('if ai.setParameters then ai.setParameters({%s=%.2f}) end', name, value))
      end
    end
    return true
  end

  -- Toggle BeamNG's in-world AI debug drawing ('off', 'trajectory', 'speeds').
  function self.setDebugDraw(mode)
    if not DEBUG_MODES[mode] then return false, 'Invalid debug draw mode.' end
    debugDraw = mode
    local obj = object()
    if obj and (state == 'racing' or state == 'held') then
      command(obj, debugDrawSnippet(debugDraw))
    end
    return true
  end

  -- Quick presets for comparing stock AI, tuned rally AI, and grip-assisted AI.
  function self.applyPreset(name)
    if name == 'stock' then
      params.turnForceCoef, params.edgeDist, params.awarenessForceCoef, params.lookAheadKv, params.staticFrictionCoefMult = 2.0, 0.0, 0.25, 0.60, 0.95
      boostAccel = 0.0
      self.setAiParams(false)
      self.setGripAssist(false)
      self.setRacing(true)
      return true
    elseif name == 'rally' then
      params.turnForceCoef, params.edgeDist, params.awarenessForceCoef, params.lookAheadKv, params.staticFrictionCoefMult = 3.5, 0.0, 0.25, 0.60, 1.10
      boostAccel = 1.0
      self.setAiParams(true)
      self.setGripAssist(false)
      self.setRacing(true)
      return true
    elseif name == 'grip' then
      params.turnForceCoef, params.edgeDist, params.awarenessForceCoef, params.lookAheadKv, params.staticFrictionCoefMult = 3.5, 0.0, 0.25, 0.60, 1.10
      boostAccel = 1.0
      self.setAiParams(true)
      self.setGripAssist(true)
      self.setRacing(true)
      return true
    end
    return false, 'Unknown AI preset.'
  end

  function self.aiConfig()
    return {
      aggression = aggression,
      avoidCars = avoidCars,
      racing = racing,
      rubberBand = rubberBand,
      gripAssist = gripAssist,
      aiParams = aiParams,
      racingLine = racingLine,
      lineMargin = lineMargin,
      boostAccel = boostAccel,
      debugDraw = debugDraw,
      turnForceCoef = params.turnForceCoef,
      edgeDist = params.edgeDist,
      awarenessForceCoef = params.awarenessForceCoef,
      lookAheadKv = params.lookAheadKv,
      staticFrictionCoefMult = params.staticFrictionCoefMult,
    }
  end

  function self.telemetry()
    return {
      s = lastS,
      speed = lastSpeed,
      vLat = lastVLat,
      roadDist = lastRoadDist,
      crashes = crashes,
      diag = lastDiag,
      total = track and track.total or nil,
    }
  end

  -- Copy all live tuning settings from another rival instance (used when spawning extra pack rivals).
  function self.copySettingsFrom(other)
    if not (other and other.aiConfig) then return end
    local c = other.aiConfig()
    aggression = c.aggression
    avoidCars = c.avoidCars
    racing = c.racing
    rubberBand = c.rubberBand
    gripAssist = c.gripAssist
    aiParams = c.aiParams
    racingLine = c.racingLine
    lineMargin = c.lineMargin
    boostAccel = c.boostAccel
    debugDraw = c.debugDraw
    params.turnForceCoef = c.turnForceCoef
    params.edgeDist = c.edgeDist
    params.awarenessForceCoef = c.awarenessForceCoef
    params.lookAheadKv = c.lookAheadKv
    params.staticFrictionCoefMult = c.staticFrictionCoefMult
  end

  -- The rival's vehicle VM received a new mapmgr.mapData (stock AI drops currentRoute on map swap):
  -- re-send the trimmed path on the next frame instead of waiting up to 1 s for the heartbeat.
  function self.onMapUpdate(vehId)
    if id and vehId == id and state == 'racing' and not holding and respawnWait <= 0 then
      mapSwaps = mapSwaps + 1
      driveTimer = M.DRIVE_INTERVAL_S
    end
  end

  -- Vehicle Lua reported that our cached chain references nodes missing from its already-synced graph.
  -- Rate-limited to 0.5 s so a transient map swap can never trigger an every-frame replan loop.
  function self.requestReplan(vehId)
    if vehId and id and vehId ~= id then return end
    if staleCooldown > 0 then return end
    staleCooldown = 0.5
    planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart = nil, nil, nil, nil, nil, nil, true
    if state == 'racing' and not holding and respawnWait <= 0 then
      driveTimer = M.DRIVE_INTERVAL_S
    end
  end

  -- The graph was replaced by a rebase or a streamed navgraph reload. On rebase, always replan;
  -- on streamed graph updates, only replan if the current path's tail node was actually removed
  -- (otherwise let the vehicle-Lua heartbeat re-bind the existing chain without mid-corner restarts).
  function self.rebased()
    prev, planEnd, lastChain, lastRawIds, lastTail, rlCommitted, rlCommittedEndS, rlForceStart, lastSpeedCap = nil, nil, nil, nil, nil, nil, nil, true, nil
    local obj = object()
    if obj and racingLine then command(obj, RL_RELEASE_CMD) end
  end
  function self.graphChanged()
    local mp = rawget(_G, 'map')
    local nodes = mp and mp.getMap and mp.getMap().nodes
    if not (lastTail and nodes and nodes[lastTail]) then
      planEnd, lastChain, lastRawIds, lastTail = nil, nil, nil, nil
    end
  end

  function self.despawn()
    if logging and log then log('I', 'earthRally', 'rival: race end (despawned/cancelled)') end
    local obj = object()
    if obj then
      if owned then
        if obj.delete then pcall(obj.delete, obj) end
      else
        command(obj,
          "ai.setMode('disabled'); if ai.setVehicleDebugMode then ai.setVehicleDebugMode({debugMode='off'}) end; "
            .. RL_RESTORE_CMD)
      end
    end
    reset()
  end

  function self.status()
    local done = 0
    for _ in pairs(splits) do done = done + 1 end
    return { id = id, state = state, checkpoints = done, splits = splits, finishTime = finishTime, gap = gap,
      s = lastS, label = label, className = className, pi = pi,
      holding = holding, assisted = assisted, aggression = aggression, avoidCars = avoidCars, racing = racing,
      rubberBand = rubberBand, gripAssist = gripAssist, aiParams = aiParams, racingLine = racingLine,
      lineMargin = lineMargin, speedCap = lastSpeedCap,
      boostAccel = boostAccel, debugDraw = debugDraw, owned = owned,
      turnForceCoef = params.turnForceCoef, edgeDist = params.edgeDist,
      awarenessForceCoef = params.awarenessForceCoef, lookAheadKv = params.lookAheadKv,
      staticFrictionCoefMult = params.staticFrictionCoefMult }
  end

  return self
end

return M
