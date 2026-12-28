-- On-demand centerline par-time estimator (Gold / Silver / Bronze) for BeamNG.Earth Rally.
-- Runs purely on api.gpsRoute() geometry + DEM elevation (no physical terrain tiles required)
-- by reusing analyzer.resampleTrack (raceline.resampleCenterline) and a grade-aware forward-backward
-- friction-circle speed integrator. Zero side effects on rival AI or raceline.solve().

local analyzer = require('earthRally/pacenotes/analyzer')
local trackMod = require('earthRally/rival/track')

local M = {}

local G = 9.81

-- Realism calibration multipliers applied to the theoretical 100% friction-circle centerline time.
M.MULT = {
  gold = 1.08,
  silver = 1.18,
  bronze = 1.30,
}

-- PI anchor profiles (m/s^2 and m/s) aligned with roster.lua's D/C/B/A/S/X performance ladder.
local PI_ANCHORS = {
  { pi = 30,  className = 'D', lat = 7.8,  brk = 8.2,  acc = 3.2, top = 42.0 },
  { pi = 45,  className = 'C', lat = 8.8,  brk = 9.0,  acc = 4.2, top = 48.0 },
  { pi = 60,  className = 'B', lat = 9.8,  brk = 9.8,  acc = 5.2, top = 54.0 },
  { pi = 76,  className = 'A', lat = 10.8, brk = 10.6, acc = 6.4, top = 62.0 },
  { pi = 92,  className = 'S', lat = 12.0, brk = 11.5, acc = 7.8, top = 70.0 },
  { pi = 110, className = 'X', lat = 13.5, brk = 12.5, acc = 9.2, top = 78.0 },
}

local CLASS_DEFAULT_PI = { D = 30, C = 45, B = 60, A = 76, S = 92, X = 110 }

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function lerp(a, b, t)
  return a + t * (b - a)
end

-- Map vehicle className and/or numeric PI to a { lat, brk, acc, top, pi, className } profile.
function M.profileForVehicle(className, pi)
  local p = tonumber(pi)
  if not p then
    p = CLASS_DEFAULT_PI[className] or 60
  end
  local cls = className
  if not cls then
    if p < 38 then cls = 'D'
    elseif p < 52 then cls = 'C'
    elseif p < 68 then cls = 'B'
    elseif p < 85 then cls = 'A'
    elseif p < 102 then cls = 'S'
    else cls = 'X' end
  end
  if p <= PI_ANCHORS[1].pi then
    local a = PI_ANCHORS[1]
    return { lat = a.lat, brk = a.brk, acc = a.acc, top = a.top, pi = p, className = cls }
  end
  local last = PI_ANCHORS[#PI_ANCHORS]
  if p >= last.pi then
    return { lat = last.lat, brk = last.brk, acc = last.acc, top = last.top, pi = p, className = cls }
  end
  for i = 1, #PI_ANCHORS - 1 do
    local a, b = PI_ANCHORS[i], PI_ANCHORS[i + 1]
    if p >= a.pi and p <= b.pi then
      local t = (p - a.pi) / (b.pi - a.pi)
      return {
        lat = lerp(a.lat, b.lat, t),
        brk = lerp(a.brk, b.brk, t),
        acc = lerp(a.acc, b.acc, t),
        top = lerp(a.top, b.top, t),
        pi = p,
        className = cls,
      }
    end
  end
  local b = PI_ANCHORS[3]
  return { lat = b.lat, brk = b.brk, acc = b.acc, top = b.top, pi = p, className = cls }
end

-- Pure: grade-aware forward-backward friction-circle travel-time integrator along uniform centerline stations.
-- Returns { rawTime, gold, silver, bronze, avgKmh, maxKmh, totalDist, times, sArr } or nil.
function M.integrate(resampled, prof, opts)
  if not (resampled and resampled.points and #resampled.points >= 3) then return nil end
  opts = opts or {}
  prof = prof or M.profileForVehicle('B', 60)
  local st = resampled.points
  local n = #st

  -- Optional start offset (e.g. ad-hoc GPS route starting ahead of s = 0).
  local startIdx = 1
  local startS = tonumber(opts.startS) or 0
  if startS > 0 then
    while startIdx < n - 2 and st[startIdx + 1].s <= startS do
      startIdx = startIdx + 1
    end
  end
  local m = n - startIdx + 1
  if m < 3 then return nil end

  local lat, brk, acc, top = prof.lat, prof.brk, prof.acc, prof.top
  local top2 = top * top
  local ds, slopeG, kap, v2, sArr = {}, {}, {}, {}, {}

  for j = 1, m do
    local p = st[startIdx + j - 1]
    sArr[j] = p.s
    local k = math.abs(p.k or 0)
    kap[j] = k
    v2[j] = k > 1e-6 and math.min(top2, lat / k) or top2
  end

  local totalDist = 0
  for j = 1, m - 1 do
    local a, b = st[startIdx + j - 1], st[startIdx + j]
    local dx, dy = b.x - a.x, b.y - a.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 1e-3 then d = 1e-3 end
    ds[j] = d
    totalDist = totalDist + d
    local sinTheta = clamp(((b.z or 0) - (a.z or 0)) / d, -0.35, 0.35)
    slopeG[j] = G * sinTheta
  end

  local entryV = math.max(0, tonumber(opts.entrySpeed) or 0)
  v2[1] = math.min(v2[1], entryV * entryV)

  local function gripLeftMid(j, w2)
    local kMid = 0.5 * (kap[j] + kap[j + 1])
    local u = w2 * kMid / lat
    return math.sqrt(math.max(0, 1.0 - u * u))
  end

  -- Forward acceleration pass
  for j = 1, m - 1 do
    local aAvail = acc * math.max(0, 1.0 - v2[j] / top2) * gripLeftMid(j, v2[j]) - slopeG[j]
    local aEff = math.max(0.4, aAvail)
    v2[j + 1] = math.min(v2[j + 1], v2[j] + 2.0 * ds[j] * aEff)
  end

  -- Backward braking pass
  for j = m - 1, 1, -1 do
    local bAvail = brk * gripLeftMid(j, v2[j + 1]) + slopeG[j]
    local bEff = math.max(1.5, bAvail)
    v2[j] = math.min(v2[j], v2[j + 1] + 2.0 * ds[j] * bEff)
  end

  -- Second forward pass to enforce continuity after braking corners
  for j = 1, m - 1 do
    local aAvail = acc * math.max(0, 1.0 - v2[j] / top2) * gripLeftMid(j, v2[j]) - slopeG[j]
    local aEff = math.max(0.4, aAvail)
    v2[j + 1] = math.min(v2[j + 1], v2[j] + 2.0 * ds[j] * aEff)
  end

  local times = { 0 }
  local maxV = 0
  local tCum = 0
  for j = 1, m - 1 do
    local v0 = math.sqrt(math.max(0, v2[j]))
    local v1 = math.sqrt(math.max(0, v2[j + 1]))
    if v0 > maxV then maxV = v0 end
    if v1 > maxV then maxV = v1 end
    local vAvg = 0.5 * (v0 + v1)
    tCum = tCum + ds[j] / math.max(1.0, vAvg)
    times[j + 1] = tCum
  end

  local avgKmh = tCum > 1e-3 and ((totalDist / tCum) * 3.6) or 0
  return {
    rawTime = tCum,
    gold = tCum * M.MULT.gold,
    silver = tCum * M.MULT.silver,
    bronze = tCum * M.MULT.bronze,
    avgKmh = avgKmh / M.MULT.gold,
    maxKmh = maxV * 3.6,
    totalDist = totalDist,
    times = times,
    sArr = sArr,
    className = prof.className,
    pi = prof.pi,
  }
end

local function timeAtS(sArr, times, targetS)
  local m = #sArr
  if m == 0 then return nil end
  if targetS <= sArr[1] then return times[1] end
  if targetS >= sArr[m] then return times[m] end
  local lo, hi = 1, m - 1
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if sArr[mid] <= targetS then lo = mid else hi = mid - 1 end
  end
  local span = sArr[lo + 1] - sArr[lo]
  local frac = span > 1e-6 and ((targetS - sArr[lo]) / span) or 0
  return times[lo] + frac * (times[lo + 1] - times[lo])
end

-- Estimate par times for a full geodetic track + DEM elev + optional vehicle info and checkpoints.
function M.estimate(track, elev, opts)
  opts = opts or {}
  local resampled = analyzer.resampleTrack(track, elev)
  if not resampled then return nil, 'Route is too short to estimate.' end
  local prof = M.profileForVehicle(opts.className, opts.pi)
  local res = M.integrate(resampled, prof, opts)
  if not res then return nil, 'Could not integrate route speed profile.' end

  local goldSplits = nil
  if type(opts.checkpoints) == 'table' and #opts.checkpoints > 0 then
    goldSplits = {}
    local hint = nil
    for i, cp in ipairs(opts.checkpoints) do
      local cpS, idx = trackMod.progress(track, cp, hint)
      hint = idx
      local rawT = cpS and timeAtS(res.sArr, res.times, cpS) or nil
      goldSplits[i] = rawT and (rawT * M.MULT.gold) or nil
    end
  end

  return {
    rawTime = res.rawTime,
    gold = res.gold,
    silver = res.silver,
    bronze = res.bronze,
    avgKmh = res.avgKmh,
    maxKmh = res.maxKmh,
    totalDist = res.totalDist,
    className = res.className,
    pi = res.pi,
    goldSplits = goldSplits,
  }
end

function M.medalForTime(par, elapsed)
  if not (par and type(elapsed) == 'number') then return nil end
  if elapsed <= par.gold then return 'Gold' end
  if elapsed <= par.silver then return 'Silver' end
  if elapsed <= par.bronze then return 'Bronze' end
  return nil
end

return M
