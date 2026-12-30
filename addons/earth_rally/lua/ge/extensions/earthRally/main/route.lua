local M = {}

function M.route(stage, a)
  local points = {}
  for i, p in ipairs(stage.checkpoints) do
    points[i] = { lat = p.lat, lon = p.lon, name = p.name or ('Checkpoint ' .. i) }
  end
  return a.gpsSetRoute(points)
end

function M.routeReady(stage, a)
  local current = a.gps()
  local finish = stage.checkpoints[#stage.checkpoints]
  if not (current and current.lat and current.lon and math.abs(current.lat - finish.lat) <= 1e-7
      and math.abs(current.lon - finish.lon) <= 1e-7 and (current.routeVersion or 0) > 0) then return false end
  local waypoints = current.waypoints or {}
  if #waypoints ~= #stage.checkpoints - 1 then return false end
  for i, p in ipairs(waypoints) do
    local expected = stage.checkpoints[i]
    if not p.lat or not p.lon or math.abs(p.lat - expected.lat) > 1e-7
        or math.abs(p.lon - expected.lon) > 1e-7 then return false end
  end
  return true
end

function M.gpsRouteReady(st, a)
  if st.adhocTeleported and st.adhocStage then return M.routeReady(st.adhocStage, a) end
  local current = a.gps and a.gps()
  if not (current and not current.planning and (current.routeVersion or 0) > 0) then return false end
  local rt = a.gpsRoute and a.gpsRoute()
  return rt ~= nil and type(rt.points) == 'table' and #rt.points >= 2
end

function M.buildGpsStage(rivalLib, a, p)
  local current = a.gps and a.gps()
  if not (current and not current.planning and (current.routeVersion or 0) > 0) then
    return nil, nil, 'Plot a GPS route on the map first.'
  end
  local rt = a.gpsRoute and a.gpsRoute()
  local track = rt and rivalLib.track(rt.points)
  if not track or track.total < 50 then
    return nil, nil, 'The GPS route is too short or not ready yet.'
  end
  local curS = rivalLib.progress(track, p) or 0
  local rem = track.total - curS
  if rem < 50 then
    return nil, nil, 'Already at the GPS destination. Plot a new route or teleport to retry.'
  end
  local checkpoints = {}
  local inter = math.min(4, math.floor(rem / 2000))
  for i = 1, inter do
    local pt = rivalLib.pointAt(track, curS + rem * i / (inter + 1))
    checkpoints[#checkpoints + 1] = { lat = pt.lat, lon = pt.lon, radius = 30, name = 'Checkpoint ' .. i }
  end
  local fin = track.pts[#track.pts]
  checkpoints[#checkpoints + 1] = { lat = fin.lat, lon = fin.lon, radius = 30, name = current.name or 'Finish' }
  local label = (type(current.name) == 'string' and current.name ~= '') and ('GPS: ' .. current.name) or 'GPS: Custom Route'
  return {
    name = label,
    start = { lat = p.lat, lon = p.lon },
    checkpoints = checkpoints,
    adhoc = true,
  }, track
end

local ALIGN_TIMEOUT_S = 15

local function finite(n)
  return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

local function resolveGroundZ(a, x, y, refZ, requireGround)
  local z, rayTop, rayLen = refZ or 0, (refZ or 0) + 2.5, 10
  local hasGround = false
  if a.groundHeight then
    local g, kind = a.groundHeight(x, y)
    if kind and kind ~= 'terrain' then return nil end
    if finite(g) then
      hasGround = true
      if refZ and refZ > g + 2 then
        z, rayTop, rayLen = refZ, refZ + 2, math.max(15, (refZ - g) + 4)
      else
        z, rayTop, rayLen = g, g + 2.5, 10
      end
    end
  end
  local ray = rawget(_G, 'castRayStatic')
  local rayHit = false
  if ray then
    local okR, hit = pcall(ray, vec3(x, y, rayTop), vec3(0, 0, -1), rayLen)
    if okR and type(hit) == 'number' and hit < rayLen then
      z = rayTop - hit
      rayHit = true
    end
  end
  if requireGround and a.groundHeight and not hasGround and not rayHit then return nil end
  return z
end

-- Resolve start-line placement distance along track: restricts projection to the opening window
-- (preventing loop/return-leg mismatches), skips OSRM initial U-turn stubs caused by pre-teleport
-- car heading, and steps past short perpendicular connector spurs onto the main road.
local function resolveStartS(stages, rivalLib, startRadius, a, track, stage, p)
  local maxDist = math.max(10, startRadius - 5)
  local s = (rivalLib.progressInRange and rivalLib.progressInRange(track, p, startRadius))
    or rivalLib.progress(track, p) or 0
  if s > startRadius then s = 0 end
  local dx0, dy0 = rivalLib.direction(a, track, s)
  if not dx0 then return nil end

  -- 1. Detect initial U-turn stub: direction reverses (>104 deg) early and returns near start.
  local bestRevS, bestRevDist = nil, nil
  local maxScan = math.min(track.total, s + 100)
  local reversed = false
  for cand = s + 15, maxScan, 5 do
    local dcx, dcy = rivalLib.direction(a, track, cand)
    if dcx and (dx0 * dcx + dy0 * dcy) < -0.25 then
      local ptC = rivalLib.pointAt(track, cand)
      local distC = stages.distance(ptC, stage.start)
      if not reversed and (cand - s <= 45) then
        reversed = true
      end
      if reversed and distC <= maxDist then
        if not bestRevDist or distC < bestRevDist then
          bestRevS, bestRevDist = cand, distC
        end
      end
    end
  end
  if bestRevS and (bestRevDist <= math.min(25, maxDist) or bestRevS - s <= 35) then
    s = bestRevS
    dx0, dy0 = rivalLib.direction(a, track, s)
    if not dx0 then return nil end
  else
    -- 2. Detect short perpendicular spur/turnout connector (>45 deg bend within first 10-20 m).
    for _ = 1, 2 do
      local nextS = s + 10
      if nextS + 5 > track.total then break end
      local dx1, dy1 = rivalLib.direction(a, track, nextS)
      if not dx1 then break end
      if (dx0 * dx1 + dy0 * dy1) < 0.707 then
        local ptNext = rivalLib.pointAt(track, nextS)
        if stages.distance(ptNext, stage.start) <= maxDist then
          s, dx0, dy0 = nextS, dx1, dy1
        else
          break
        end
      else
        break
      end
    end
  end

  local pt = rivalLib.pointAt(track, s)
  if stages.distance(pt, stage.start) > maxDist then return nil end
  return s, pt, dx0, dy0
end

-- Stage 1 fallback: align immediately to the closest loaded navgraph road segment facing toward
-- checkpoint 1 (or the legal one-way direction), so the car is aligned even before GPS finishes.
function M.alignVehicleToRoad(stages, startRadius, a, v, stage, p)
  local mp = rawget(_G, 'map')
  if not (mp and mp.getMap and mp.findClosestRoad) then return false end
  local okM, m = pcall(mp.getMap)
  if not (okM and type(m) == 'table' and m.nodes) then return false end
  local vx, vy, vz
  if v.getPosition then
    local vp = v:getPosition()
    if vp then vx, vy, vz = vp.x, vp.y, vp.z end
  end
  if not vx then
    vx, vy = a.toGame(p.lat, p.lon, 0)
    vz = p.z or 0
  end
  if not (vx and vy) then return false end
  local okR, n1, n2, dist = pcall(mp.findClosestRoad, vec3(vx, vy, vz or 0))
  if not (okR and n1 and n2 and type(dist) == 'number' and dist <= 30) then return false end
  local aNode, bNode = m.nodes[n1], m.nodes[n2]
  if not (aNode and bNode and aNode.pos and bNode.pos) then return false end
  local rx, ry = bNode.pos.x - aNode.pos.x, bNode.pos.y - aNode.pos.y
  local segLen = math.sqrt(rx * rx + ry * ry)
  if segLen < 1e-3 then return false end
  local ux, uy = rx / segLen, ry / segLen

  local link = (aNode.links and aNode.links[n2]) or (bNode.links and bNode.links[n1])
  if type(link) == 'table' and link.oneWay and link.inNode ~= nil then
    if link.inNode == n2 then ux, uy = -ux, -uy end
  elseif stage.checkpoints and stage.checkpoints[1] then
    local cx, cy = a.toGame(stage.checkpoints[1].lat, stage.checkpoints[1].lon, 0)
    if cx and cy and (ux * (cx - vx) + uy * (cy - vy)) < 0 then
      ux, uy = -ux, -uy
    end
  end

  local t = math.max(0, math.min(1, ((vx - aNode.pos.x) * rx + (vy - aNode.pos.y) * ry) / (segLen * segLen)))
  local px, py = aNode.pos.x + t * rx, aNode.pos.y + t * ry
  local sx, sy = a.toGame(stage.start.lat, stage.start.lon, 0)
  if sx and sy then
    local maxDist = math.max(10, startRadius - 5)
    if math.sqrt((px - sx) ^ 2 + (py - sy) ^ 2) > maxDist then return false end
  end
  local teleporter = rawget(_G, 'spawn')
  if not (teleporter and teleporter.safeTeleport) then return false end
  local z = resolveGroundZ(a, px, py, p.z, false)
  if not z then return false end
  local ok = pcall(teleporter.safeTeleport, v, vec3(px, py, z + 0.5),
    quatFromDir(vec3(ux, uy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  if ok and log then
    log('I', 'earthRally', string.format('align[road]: %s heading=%.0f deg',
      tostring(stage.name), (math.deg(math.atan2(ux, uy)) + 360) % 360))
  end
  return ok == true
end

function M.alignVehicleToRoute(stages, rivalLib, startRadius, a, v, stage, p, skipIfAligned)
  local rt = a.gpsRoute and a.gpsRoute()
  local track = rt and rivalLib.track(rt.points)
  if not track or track.total < 10 then return false end
  local _, pt, dx, dy = resolveStartS(stages, rivalLib, startRadius, a, track, stage, p)
  if not (pt and dx) then return false end
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  local teleporter = rawget(_G, 'spawn')
  if not (x and teleporter and teleporter.safeTeleport) then return false end
  if skipIfAligned and v.getDirectionVector and v.getPosition then
    local okD, curDir = pcall(v.getDirectionVector, v)
    local okP, curPos = pcall(v.getPosition, v)
    if okD and curDir and okP and curPos then
      local fl = math.sqrt(curDir.x * curDir.x + curDir.y * curDir.y)
      if fl > 1e-3 then
        local dot = (curDir.x / fl) * dx + (curDir.y / fl) * dy
        local dist = math.sqrt((curPos.x - x) ^ 2 + (curPos.y - y) ^ 2)
        if dot >= 0.94 and dist <= 8 then
          if log then
            log('I', 'earthRally', string.format('align[gps]: %s already aligned (dot=%.2f, dist=%.1fm)',
              tostring(stage.name), dot, dist))
          end
          return true
        end
      end
    end
  end
  local z = resolveGroundZ(a, x, y, p.z, false)
  if not z then return false end
  local ok = pcall(teleporter.safeTeleport, v, vec3(x, y, z + 0.5),
    quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  if ok and log then
    log('I', 'earthRally', string.format('align[gps]: %s heading=%.0f deg',
      tostring(stage.name), (math.deg(math.atan2(dx, dy)) + 360) % 360))
  end
  return ok == true
end

function M.tryAlignToRoute(ctx, dtReal)
  local st = ctx.st
  local stage = (st.selected == 0) and st.adhocStage or st.list[st.selected]
  local a = ctx.api()
  if not stage or not a or not a.inWorld() or not a.connected() or not a.ready() or a.rebasing() then return end
  local p, v = a.pose(), ctx.vehicle()
  if not p or p.camera or not v then return end
  if ctx.stages.distance(p, stage.start) > ctx.CFG.START_RADIUS then
    st.alignPending, st.alignTimer, st.roadAligned = false, nil, false
    return
  end
  if (p.speed or 0) > 2 then return end

  local g = a.gps and a.gps()
  local rt = a.gpsRoute and a.gpsRoute()
  local gpsReady = not (g and g.planning)
    and M.routeReady(stage, a)
    and rt and type(rt.points) == 'table' and #rt.points >= 2
    and not (g and rt.version and g.routeVersion and rt.version ~= g.routeVersion)

  if not gpsReady then
    -- Do not time out while waiting for GPS in a new area; align immediately to the road graph if available.
    if not st.roadAligned then
      if M.alignVehicleToRoad(ctx.stages, ctx.CFG.START_RADIUS, a, v, stage, p) then
        st.roadAligned = true
      end
    end
    return
  end

  st.alignTimer = (st.alignTimer or 0) + math.max(0, dtReal or 0)
  if st.alignTimer > ALIGN_TIMEOUT_S then
    st.alignPending, st.alignTimer, st.roadAligned = false, nil, false
    return
  end
  if M.alignVehicleToRoute(ctx.stages, ctx.rivalLib, ctx.CFG.START_RADIUS, a, v, stage, p, st.roadAligned) then
    st.alignPending, st.alignTimer, st.roadAligned = false, nil, false
  end
end

-- Local recovery hop along the active route using spawn.safeTeleport (same primitive as rival respawn),
-- without calling BeamNG.Earth's api.teleport so no full map reload is triggered.
function M.teleportForward(ctx, distM)
  local st = ctx.st
  if st.state == 'teleporting' then return false, 'Wait for teleport to finish.' end
  if st.state == 'countdown' or st.heldId then return false, 'Wait for the countdown to finish.' end
  local a, why = ctx.api()
  if not a then return false, why end
  if not a.inWorld() or not a.connected() or not a.ready() or a.rebasing() then
    return false, 'Wait for BeamNG.Earth to finish loading.'
  end
  local p, v = a.pose(), ctx.vehicle()
  if not p or p.camera or not v then return false, 'Enter a vehicle first.' end
  local rt = a.gpsRoute and a.gpsRoute()
  local track = (rt and type(rt.points) == 'table' and #rt.points >= 2 and ctx.rivalLib.track(rt.points))
    or st.paceTrack
  if not track or track.total < 1 then
    return false, 'No GPS route is ready.'
  end
  local stepM = tonumber(distM) or 50
  if stepM <= 0 then stepM = 50 end
  local curS = ctx.rivalLib.progress(track, p, st.paceHint) or 0
  local targetS = math.min(track.total, curS + stepM)
  local pt = ctx.rivalLib.pointAt(track, targetS)
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  local dx, dy = ctx.rivalLib.direction(a, track, targetS)
  local teleporter = rawget(_G, 'spawn')
  if not (x and dx and teleporter and teleporter.safeTeleport) then
    return false, 'Teleport forward is unavailable.'
  end
  local z = resolveGroundZ(a, x, y, p.z, true)
  if not z then
    return false, 'Terrain ahead is not loaded yet.'
  end
  local ok = pcall(teleporter.safeTeleport, v, vec3(x, y, z + 1),
    quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  if not ok then return false, 'Could not teleport vehicle forward.' end
  if st.state == 'running' then
    st.previous = nil
    st.paceHint = nil
  end
  st.message = string.format('Teleported %.0f m forward along route.', stepM)
  return true
end

return M
