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

function M.alignVehicleToRoute(stages, rivalLib, startRadius, a, v, stage, p)
  local rt = a.gpsRoute and a.gpsRoute()
  local track = rt and rivalLib.track(rt.points)
  if not track or track.total < 10 then return false end
  local s = rivalLib.progress(track, p) or 0
  if s > startRadius then s = 0 end
  local pt = rivalLib.pointAt(track, s)
  if stages.distance(pt, stage.start) > startRadius - 5 then return false end
  local x, y = a.toGame(pt.lat, pt.lon, 0)
  local dx, dy = rivalLib.direction(a, track, s)
  local teleporter = rawget(_G, 'spawn')
  if not (x and dx and teleporter and teleporter.safeTeleport) then return false end
  local z, rayTop, rayLen = p.z or 0, (p.z or 0) + 2.5, 10
  if a.groundHeight then
    local g, kind = a.groundHeight(x, y)
    if kind and kind ~= 'terrain' then return false end
    if type(g) == 'number' and g == g and math.abs(g) < math.huge then
      if p.z and p.z > g + 2 then
        z, rayTop, rayLen = p.z, p.z + 2, math.max(15, (p.z - g) + 4)
      else
        z, rayTop, rayLen = g, g + 2.5, 10
      end
    end
  end
  local ray = rawget(_G, 'castRayStatic')
  if ray then
    local okR, hit = pcall(ray, vec3(x, y, rayTop), vec3(0, 0, -1), rayLen)
    if okR and type(hit) == 'number' and hit < rayLen then z = rayTop - hit end
  end
  local ok = pcall(teleporter.safeTeleport, v, vec3(x, y, z + 0.5),
    quatFromDir(vec3(dx, dy, 0), vec3(0, 0, 1)), nil, nil, false, nil, true)
  return ok == true
end

function M.tryAlignToRoute(ctx)
  local st = ctx.st
  local stage = (st.selected == 0) and st.adhocStage or st.list[st.selected]
  local a = ctx.api()
  if not stage or not a or not a.inWorld() or not a.connected() or not a.ready() or a.rebasing() then return end
  local g = a.gps and a.gps()
  if g and g.planning then return end
  if not M.routeReady(stage, a) then return end
  local rt = a.gpsRoute and a.gpsRoute()
  if not (rt and type(rt.points) == 'table' and #rt.points >= 2) then return end
  local p, v = a.pose(), ctx.vehicle()
  if not p or p.camera or not v then return end
  if ctx.stages.distance(p, stage.start) > ctx.CFG.START_RADIUS then st.alignPending = false return end
  if (p.speed or 0) > 2 then return end
  st.alignPending = false
  M.alignVehicleToRoute(ctx.stages, ctx.rivalLib, ctx.CFG.START_RADIUS, a, v, stage, p)
end

return M
