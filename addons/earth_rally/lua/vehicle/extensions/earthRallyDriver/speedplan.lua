-- 3D forward-backward friction-circle speed planner & arc-length sampler for earthRallyDriver.lua.

local M = {}

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

-- Compute forward-backward friction-circle target speeds along `st.path` using the car's live tire grip.
function M.rebuildSpeeds(st, cfg, calibration)
  local path = st.path
  if not path or #path < 2 then return end
  if not st.wheelBaseMeasured then calibration.measureVehicleGeometry(st, cfg) end
  local n = #path
  local mu = calibration.updateMuSmooth(st, cfg, 0)
  local skill = clamp(st.params.aggression or 1.0, cfg.SKILL_MIN, cfg.SKILL_MAX)
  st.lastMu = mu
  local aLat = mu * cfg.G * cfg.BASE_GRIP * skill
  if st.rolloverALat and st.rolloverALat < aLat then
    aLat = st.rolloverALat
  end
  st.currentALat = aLat
  if not st.muLogged and log then
    st.muLogged = true
    local kFrontEff = st.kFrontBase * clamp(cfg.MU_SLIP_REF / math.max(mu, 0.45), 0.75, 2.4)
    log('I', 'earthRally', string.format(
      'earthRallyDriver: rawMu=%.3f skill=%.2f aLat=%.2f m/s2 (%.2f g) ssfCap=%s kF=%.4f aero=%.5f',
      mu, skill, aLat, aLat / cfg.G, st.rolloverALat and string.format('%.2f', st.rolloverALat) or 'off', kFrontEff, st.aeroDownCoef))
  end
  local nomABrk = aLat * 0.90
  st.nomABrk = nomABrk
  local brkScale = clamp(st.brkScale or 1.0, 0.55, 1.0)
  st.lastBrkScale = brkScale
  local aBrk = nomABrk * brkScale
  st.currentABrk = math.max(0.8, aBrk)
  local skillFrac = (skill - cfg.SKILL_MIN) / (cfg.SKILL_MAX - cfg.SKILL_MIN)
  st.currentThrottleCap = cfg.THROTTLE_CAP_MIN + (1.0 - cfg.THROTTLE_CAP_MIN) * skillFrac
  local aAcc = math.min(aLat * 1.10, 14.0) * st.currentThrottleCap
  local topV = math.max(5.0, math.min(st.params.speedCap or 200.0, 80.0))
  local top2 = topV * topV

  -- Extract and denoise 3D elevation z to guard against single-station DEM/OSM spikes.
  -- 3-point median eliminates single-station spikes while preserving constant grades exactly,
  -- followed by light [0.25, 0.5, 0.25] smoothing for multi-point DEM ripple.
  local zRaw = {}
  for i = 1, n do
    local zi = path[i].z
    if type(zi) == 'number' and zi == zi then
      zRaw[i] = zi
    else
      zRaw[i] = i > 1 and zRaw[i - 1] or 0.0
    end
  end

  local zMed = {}
  zMed[1] = zRaw[1]
  zMed[n] = zRaw[n]
  for i = 2, n - 1 do
    local a, b, c = zRaw[i - 1], zRaw[i], zRaw[i + 1]
    if a > b then a, b = b, a end
    if b > c then b, c = c, b end
    if a > b then a, b = b, a end
    zMed[i] = b
  end

  local zSmooth = {}
  zSmooth[1] = zMed[1]
  zSmooth[n] = zMed[n]
  for i = 2, n - 1 do
    zSmooth[i] = 0.25 * zMed[i - 1] + 0.5 * zMed[i] + 0.25 * zMed[i + 1]
  end

  -- Per-segment sin(grade): negative downhill, positive uphill, 0 on flat or degenerate/bogus jumps.
  local sinTheta = {}
  for i = 1, n - 1 do
    local ds = path[i + 1].s - path[i].s
    local dz = zSmooth[i + 1] - zSmooth[i]
    if ds < 0.5 or math.abs(dz) > ds then
      sinTheta[i] = 0.0
    else
      sinTheta[i] = clamp(dz / math.sqrt(ds * ds + dz * dz), -0.30, 0.30)
    end
  end

  local v2 = {}
  local aeroGain = st.aeroDownCoef > 1e-6 and (aLat * (st.aeroDownCoef / cfg.G)) or 0.0
  for i = 1, n do
    local ak = math.abs(path[i].k or 0)
    if ak > 1e-5 then
      local aLatEff = aLat
      -- Gentle crest normal-load reduction in corners only (0 on flat, constant grades, or straights).
      if i > 1 and i < n then
        local dsAvg = 0.5 * ((path[i].s - path[i - 1].s) + (path[i + 1].s - path[i].s))
        if dsAvg >= 0.5 then
          local kVert = (sinTheta[i - 1] - sinTheta[i]) / dsAvg
          if kVert > 0.002 then
            local v2Nom = math.min(top2, aLat / ak)
            local unload = clamp(v2Nom * kVert / cfg.G, 0.0, 0.30)
            aLatEff = aLat * (1.0 - 0.5 * unload)
          end
        end
      end
      -- Closed-form speed-dependent aero downforce boost: v^2*|k| = aLatEff*(1 + aeroDownCoef*v^2/G),
      -- capped at +40% over static aLatEff so aero cars carry real fast-sweeper speed safely.
      local v2Corner = aLatEff / ak
      if aeroGain > 0.0 then
        local denom = math.max(ak * 0.714, ak - aeroGain)
        v2Corner = aLatEff / denom
      end
      v2[i] = math.min(top2, v2Corner)
    else
      v2[i] = top2
    end
  end

  -- Segment midpoint curvature avoids a zero-grip plateau on the two segments flanking a sharp apex.
  local function gripLeftMid(i, w2)
    local kMid = 0.5 * (math.abs(path[i].k or 0) + math.abs(path[i + 1].k or 0))
    local u = w2 * kMid / math.max(aLat, 1.0)
    return math.sqrt(math.max(0.0, 1.0 - u * u))
  end

  -- Cap far-end speed for corners hiding beyond a truncated map-tile boundary (scale-invariant in mu/skill).
  if st.tailK and st.tailK > 1e-5 then
    v2[n] = math.min(v2[n], aLat / st.tailK)
  end

  -- Backward braking pass (far end keeps its corner/tail-limited speed, never brakes to 0 on rolling windows).
  -- Downhill (sinTheta < 0) reduces net braking decel by |G * sinTheta|; uphill gets a modest capped bonus.
  for i = n - 1, 1, -1 do
    local ds = math.max(0.1, path[i + 1].s - path[i].s)
    local bBase = aBrk * gripLeftMid(i, v2[i + 1])
    local sGrade = sinTheta[i]
    local b = bBase
    if sGrade < 0.0 then
      local dhWeight = sGrade < -0.04 and (1.0 + 1.2 * sGrade) or 1.0
      b = math.max(math.min(1.0, bBase * 0.5), bBase * dhWeight + cfg.G * sGrade)
    elseif sGrade > 0.0 then
      b = bBase + 0.5 * cfg.G * sGrade
    end
    v2[i] = math.min(v2[i], v2[i + 1] + 2.0 * ds * b)
  end

  -- Forward acceleration pass inside friction circle, accounting for road grade.
  for i = 1, n - 1 do
    local ds = math.max(0.1, path[i + 1].s - path[i].s)
    local aBase = aAcc * math.max(0.05, 1.0 - v2[i] / top2) * gripLeftMid(i, v2[i])
    local sGrade = sinTheta[i]
    local a = aBase
    if sGrade > 0.0 then
      a = math.max(math.min(0.5, aBase), aBase - cfg.G * sGrade)
    elseif sGrade < 0.0 then
      a = aBase - cfg.G * sGrade
    end
    v2[i + 1] = math.min(v2[i + 1], v2[i] + 2.0 * ds * a)
  end

  for i = 1, n do
    path[i].v = math.sqrt(math.max(0.0, v2[i]))
  end
end

-- Sample interpolated curvature and target speed at arc-length `targetS` along `path`.
function M.sampleAtS(path, startIdx, targetS)
  local n = #path
  local i = clamp(startIdx or 1, 1, n - 1)
  while i < n - 1 and path[i + 1].s < targetS do i = i + 1 end
  while i > 1 and path[i].s > targetS do i = i - 1 end
  local a, b = path[i], path[i + 1]
  local span = b.s - a.s
  local t = span > 1e-4 and clamp((targetS - a.s) / span, 0, 1) or 0
  local k = a.k + t * (b.k - a.k)
  local v = a.v + t * (b.v - a.v)
  return k, v
end

-- Sample interpolated curvature, target speed, and left/right corridor half-widths at `targetS`.
function M.sampleAllAtS(path, startIdx, targetS)
  local n = #path
  local i = clamp(startIdx or 1, 1, n - 1)
  while i < n - 1 and path[i + 1].s < targetS do i = i + 1 end
  while i > 1 and path[i].s > targetS do i = i - 1 end
  local a, b = path[i], path[i + 1]
  local span = b.s - a.s
  local t = span > 1e-4 and clamp((targetS - a.s) / span, 0, 1) or 0
  local k = a.k + t * (b.k - a.k)
  local v = a.v + t * (b.v - a.v)
  local rL = a.rL + t * (b.rL - a.rL)
  local rR = a.rR + t * (b.rR - a.rR)
  return k, v, rL, rR, i
end

return M
