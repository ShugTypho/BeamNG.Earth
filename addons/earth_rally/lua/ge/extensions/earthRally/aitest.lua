local M = {}
local FILE = '/settings/earthRally-ai-runs.json'
local MAX_RUNS = 20
local MAX_SAMPLES = 1800
local SAMPLE_INTERVAL_S = 1.0
local OFF_ROAD_M = 12

local function round(n, digits)
  if type(n) ~= 'number' or n ~= n then return nil end
  local f = 10 ^ (digits or 2)
  return math.floor(n * f + 0.5) / f
end

function M.new()
  local active = nil
  local lastSummary = nil
  local saveWarning = nil
  local self = {}

  function self.start(stageName, vehicleInfo, config)
    active = {
      stage = stageName or 'Unknown',
      vehicle = vehicleInfo or {},
      config = config or {},
      samples = {},
      sampleTimer = 0,
      crashes = 0,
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
    }
    saveWarning = nil
  end

  function self.noteCrash()
    if active then active.crashes = active.crashes + 1 end
  end

  function self.tick(dtSim, runTime, s, speed, vLat, roadDist, diag)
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
    active.sampleTimer = active.sampleTimer + dt
    if active.sampleTimer >= SAMPLE_INTERVAL_S and #active.samples < MAX_SAMPLES then
      active.sampleTimer = 0
      active.samples[#active.samples + 1] = {
        t = round(runTime, 2),
        s = round(s, 1),
        spd = round(speed, 2),
        vLat = round(vLat or 0, 2),
        roadD = round(roadDist, 1),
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
      timestamp = os.date and os.date('!%Y-%m-%dT%H:%M:%SZ') or tostring(os.time and os.time() or 0),
      stage = active.stage,
      vehicle = active.vehicle,
      reason = reason or 'cancelled',
      finishTime = round(finishTime, 3),
      reachedM = round(reachedS, 1),
      totalM = round(totalDist, 1),
      avgSpeed = round(avgSpeed, 2),
      maxSpeed = round(active.maxSpeed, 2),
      crashes = active.crashes,
      offRoadS = round(active.offRoadS, 2),
      replans = active.replans,
      rlAppends = active.rlAppends,
      rlRestarts = active.rlRestarts,
      mapSwaps = active.mapSwaps,
      getPathRate = round(getPathRate, 3),
      splits = splits,
      config = active.config,
      samples = active.samples,
    }
    lastSummary = {
      stage = record.stage,
      reason = record.reason,
      finishTime = record.finishTime,
      avgKmh = round(avgSpeed * 3.6, 1),
      maxKmh = round(active.maxSpeed * 3.6, 1),
      crashes = record.crashes,
      offRoadS = record.offRoadS,
      getPathRate = record.getPathRate,
    }
    active = nil

    local fs, read, write = rawget(_G, 'FS'), rawget(_G, 'jsonReadFile'), rawget(_G, 'jsonWriteFile')
    if not (fs and fs.fileExists and type(read) == 'function' and type(write) == 'function') then
      return lastSummary
    end
    local runs = {}
    local existsOk, exists = pcall(fs.fileExists, fs, FILE)
    if existsOk and exists then
      local ok, data = pcall(read, FILE)
      if ok and type(data) == 'table' and type(data.runs) == 'table' then runs = data.runs end
    end
    runs[#runs + 1] = record
    while #runs > MAX_RUNS do table.remove(runs, 1) end
    local ok, res = pcall(write, FILE, { version = 1, runs = runs }, true)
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
