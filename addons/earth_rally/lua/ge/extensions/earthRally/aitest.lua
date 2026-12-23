local M = {}
local RUN_DIR = '/settings/earthRally-runs'
local MAX_SAMPLES = 3600
local MAX_TRACES = 120
local SAMPLE_INTERVAL_S = 0.5
local OFF_ROAD_M = 12

local function round(n, digits)
  if type(n) ~= 'number' or n ~= n then return nil end
  local f = 10 ^ (digits or 2)
  return math.floor(n * f + 0.5) / f
end

-- Deterministic route identifier from stage name + track geometry (distinguishes custom GPS routes).
function M.routeMeta(stageName, track)
  local pts = track and (track.pts or track.points)
  local totalM = track and track.total or 0
  local h = 5381
  local function mixStr(str)
    for i = 1, #str do
      h = (h * 33 + string.byte(str, i)) % 16777216
    end
  end
  local startGeo, endGeo = nil, nil
  if type(pts) == 'table' and #pts >= 2 then
    local p1, pN = pts[1], pts[#pts]
    startGeo = { lat = round(p1.lat, 5), lon = round(p1.lon, 5) }
    endGeo = { lat = round(pN.lat, 5), lon = round(pN.lon, 5) }
    local step = math.max(1, math.floor(#pts / 24))
    for i = 1, #pts, step do
      mixStr(string.format('%.4f,%.4f;', pts[i].lat or 0, pts[i].lon or 0))
    end
    mixStr(string.format('%.4f,%.4f;%.0f', pN.lat or 0, pN.lon or 0, totalM))
  else
    mixStr(tostring(stageName or 'unknown') .. ':' .. string.format('%.0f', totalM))
  end
  local hash6 = string.format('%06x', h)
  local name = tostring(stageName or 'Unknown')
  local id
  if name:lower():find('custom route', 1, true) and startGeo then
    id = string.format('gps_%.2f_%.2f_%dm_%s', startGeo.lat, startGeo.lon, math.floor(totalM + 0.5), hash6)
  else
    local slug = name:lower():gsub('[^a-z0-9]+', '_'):gsub('^_+', ''):gsub('_+$', '')
    if slug == '' then slug = 'route' end
    id = string.format('%s_%dm_%s', slug, math.floor(totalM + 0.5), hash6)
  end
  return { routeId = id, startGeo = startGeo, endGeo = endGeo, waypoints = pts and #pts or 0 }
end

function M.new()
  local active = nil
  local lastSummary = nil
  local saveWarning = nil
  local self = {}

  function self.start(stageName, vehicleInfo, config, routeMeta)
    active = {
      stage = stageName or 'Unknown',
      routeId = routeMeta and routeMeta.routeId or nil,
      startGeo = routeMeta and routeMeta.startGeo or nil,
      endGeo = routeMeta and routeMeta.endGeo or nil,
      vehicle = vehicleInfo or {},
      config = config or {},
      samples = {},
      replansTrace = {},
      sampleTimer = 0,
      crashes = 0,
      maxDamage = 0,
      offRoadS = 0,
      replans = 0,
      getPathHits = 0,
      rlAppends = 0,
      rlRestarts = 0,
      mapSwaps = 0,
      speedSum = 0,
      speedTime = 0,
      maxSpeed = 0,
      lastReplanSeq = 0,
      lastTraceSeq = 0,
    }
    saveWarning = nil
  end

  function self.noteCrash()
    if active then active.crashes = active.crashes + 1 end
  end

  function self.tick(dtSim, runTime, s, speed, vLat, roadDist, diag, extra)
    if not active then return end
    local dt = math.max(0, dtSim or 0)
    if dt > 0 and speed and speed <= 150 then
      active.speedSum = active.speedSum + speed * dt
      active.speedTime = active.speedTime + dt
      if speed > active.maxSpeed then active.maxSpeed = speed end
    end
    if dt > 0 and roadDist and roadDist > OFF_ROAD_M then
      active.offRoadS = active.offRoadS + dt
    end
    local dmg = extra and extra.dmg or nil
    if type(dmg) == 'number' and dmg > active.maxDamage then
      active.maxDamage = dmg
    end
    if diag then
      if diag.rlAppends then active.rlAppends = diag.rlAppends end
      if diag.rlRestarts then active.rlRestarts = diag.rlRestarts end
      if diag.mapSwaps then active.mapSwaps = diag.mapSwaps end
    end
    if diag and diag.replanSeq and diag.replanSeq ~= active.lastReplanSeq then
      active.lastReplanSeq = diag.replanSeq
      active.replans = active.replans + 1
      if diag.src == 'getPath' then active.getPathHits = active.getPathHits + 1 end
    end
    local tr = extra and extra.trace or nil
    if tr and tr.seq and tr.seq ~= active.lastTraceSeq and #active.replansTrace < MAX_TRACES then
      active.lastTraceSeq = tr.seq
      active.replansTrace[#active.replansTrace + 1] = {
        seq = tr.seq,
        t = round(runTime, 2),
        s = tr.s,
        src = tr.src,
        nodes = tr.nodes,
        line = tr.line,
      }
    end
    active.sampleTimer = active.sampleTimer + dt
    if active.sampleTimer >= SAMPLE_INTERVAL_S and #active.samples < MAX_SAMPLES then
      active.sampleTimer = 0
      local drv = extra and extra.driver or nil
      active.samples[#active.samples + 1] = {
        t = round(runTime, 2),
        s = round(s, 1),
        spd = round(speed, 2),
        vLat = round(vLat or 0, 2),
        roadD = round(roadDist, 1),
        lat = extra and round(extra.lat, 5) or nil,
        lon = extra and round(extra.lon, 5) or nil,
        z = extra and round(extra.z, 1) or nil,
        dmg = dmg and round(dmg, 1) or nil,
        thr = drv and round(drv.thr, 3) or nil,
        brk = drv and round(drv.brk, 3) or nil,
        str = drv and round(drv.str, 3) or nil,
        pbrk = drv and drv.pbrk or nil,
        psiE = drv and round(drv.psiE, 3) or nil,
        eY = drv and round(drv.eY, 2) or nil,
        k = drv and round(drv.k, 4) or nil,
        vTgt = drv and round(drv.vTgt, 2) or nil,
        pathS = drv and round(drv.pathS, 1) or nil,
        pathLen = drv and round(drv.pathLen, 1) or nil,
        rL = drv and round(drv.rL, 2) or nil,
        rR = drv and round(drv.rR, 2) or nil,
        avoidCap = drv and drv.avoidCap and round(drv.avoidCap, 2) or nil,
        avoidShift = drv and drv.avoidShift and drv.avoidShift ~= 0 and round(drv.avoidShift, 2) or nil,
        mu = drv and round(drv.mu, 3) or nil,
        runway = diag and round(diag.runway, 0) or nil,
        tailV = diag and round(diag.tailV, 1) or nil,
        src = diag and diag.src or nil,
      }
    end
  end

  function self.finish(reason, finishTime, splits, reachedS, totalDist)
    if not active then return nil end
    local avgSpeed = active.speedTime > 0 and (active.speedSum / active.speedTime) or 0
    local getPathRate = active.replans > 0 and (active.getPathHits / active.replans) or 1
    local record = {
      version = 2,
      timestamp = os.date and os.date('!%Y-%m-%dT%H:%M:%SZ') or tostring(os.time and os.time() or 0),
      stage = active.stage,
      routeId = active.routeId,
      startGeo = active.startGeo,
      endGeo = active.endGeo,
      vehicle = active.vehicle,
      reason = reason or 'cancelled',
      finishTime = round(finishTime, 3),
      reachedM = round(reachedS, 1),
      totalM = round(totalDist, 1),
      avgSpeed = round(avgSpeed, 2),
      maxSpeed = round(active.maxSpeed, 2),
      crashes = active.crashes,
      maxDamage = round(active.maxDamage, 1),
      offRoadS = round(active.offRoadS, 2),
      replans = active.replans,
      rlAppends = active.rlAppends,
      rlRestarts = active.rlRestarts,
      mapSwaps = active.mapSwaps,
      getPathRate = round(getPathRate, 3),
      splits = splits,
      config = active.config,
      samples = active.samples,
      replansTrace = active.replansTrace,
    }
    local safeTs = tostring(record.timestamp):gsub('[^%w%-_]', '-')
    local safeRoute = tostring(record.routeId or 'run'):gsub('[^%w%-_]', '_')
    local filePath = string.format('%s/%s_%s.json', RUN_DIR, safeTs, safeRoute)
    lastSummary = {
      stage = record.stage,
      routeId = record.routeId,
      file = filePath,
      reason = record.reason,
      finishTime = record.finishTime,
      avgKmh = round(avgSpeed * 3.6, 1),
      maxKmh = round(active.maxSpeed * 3.6, 1),
      crashes = record.crashes,
      maxDamage = record.maxDamage,
      offRoadS = record.offRoadS,
      getPathRate = record.getPathRate,
    }
    active = nil

    local fs, write = rawget(_G, 'FS'), rawget(_G, 'jsonWriteFile')
    if not (type(write) == 'function') then
      return lastSummary
    end
    if fs and fs.directoryCreate then pcall(fs.directoryCreate, fs, RUN_DIR, true) end
    local ok, res = pcall(write, filePath, record, true)
    if not ok or res == false then saveWarning = 'Could not save AI test telemetry.' end
    return lastSummary
  end

  function self.cancel() active = nil end

  function self.summary()
    return {
      recording = active ~= nil,
      crashes = active and active.crashes or (lastSummary and lastSummary.crashes or 0),
      last = lastSummary,
      warning = saveWarning,
    }
  end

  return self
end

return M
