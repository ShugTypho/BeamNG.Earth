-- Custom high-speed racing-line controller for BeamNG.Earth Rally.
-- Replaces stock ai.lua when Custom AI is enabled: tracks raceline.lua's 3D trajectory directly
-- using an augmented high-speed Stanley controller (front-axle Stanley + front-axle slip
-- feedforward + yaw-rate & transient slip-angle damping) and a vehicle-side forward-backward
-- friction-circle speed planner scaled by the car's real static friction coefficient.
-- Sends commands with source = 'ai' so earthRallyAssist.lua (per-axle threshold braking & TC)
-- composes cleanly on top with zero physics hacks.

local M = {}

local G = 9.81
local BASE_GRIP = 0.70         -- BeamNG obj:getStaticFrictionCoef() is raw contact-patch static mu (~1.5 on sport tires -> ~1.05 g whole-car)
local SKILL_MIN = 0.60         -- lowest Custom AI difficulty multiplier (Easy)
local SKILL_MAX = 1.00         -- highest Custom AI difficulty multiplier (Pro; no Alien until headroom proven)
local THROTTLE_CAP_MIN = 0.75  -- pedal throttle ceiling at SKILL_MIN (scales linearly to 1.0 at SKILL_MAX)
local MAX_STEER_RAD = 0.56     -- default front-wheel lock angle (rad, ~32 deg; refined online via nodeVecPlanarCosRightForward)
local STEER_RATE_LIMIT = 8.0   -- normalized steer units / sec (chatter guard above FILTER_AI's 4.0*rateMult smoother)
local K_CTE = 2.4              -- Stanley cross-track gain
local V_SOFT = 6.0             -- Stanley low-speed softening (m/s)
local K_FRONT_SLIP = 0.0082    -- nominal front-axle slip compliance (rad / (m/s^2), ~4.6 deg/g on tarmac; scaled by wF and 1/mu)
local MU_SLIP_REF = 1.40       -- reference contact-patch static friction coef for K_FRONT_SLIP (tarmac ~1.4-1.5, gravel ~0.6-0.9)
local SSF_SAFETY = 0.80        -- keep lateral accel <= 80% of Static Stability Factor T/(2*hCG) to prevent tall-vehicle rollovers
local K_YAW = 0.14             -- yaw-rate damping gain (rad / (rad/s))
local K_BETA = 0.30            -- transient excess body slip-angle countersteer gain (high-passed, zero steady-state bias)
local BETA_DEADZONE = math.rad(2.0) -- ignore small slip transients <= 2.0 deg; catch snap oversteer early
local BETA_HP_TAU = 0.60       -- high-pass filter time constant (s) separating steady cornering slip from snap oversteer
local LOOK_CURV_T = 0.18       -- curvature feedforward preview time (s)
local LOOK_SPEED_T = 0.25      -- speed-profile braking preview time (s)
local KP_THROTTLE = 0.45       -- throttle proportional gain (1 / (m/s))
local KP_BRAKE = 0.32          -- brake proportional gain (1 / (m/s))
local AVOID_DIST_MAX = 120.0   -- max path-s lookahead for car avoidance (m)
local AVOID_LAT_MAX = 2.6      -- lateral overlap threshold for car avoidance (m)
local AVOID_STOP_GAP = 7.5     -- bumper-to-bumper safety gap for stopped cars (m)
local PATH_TTL_S = 8.0         -- expire stale paths if GE stops heartbeating/updating (s)
local OBSTACLE_TTL_S = 1.5     -- expire stale GE obstacle snapshots (s)
local TELEMETRY_INTERVAL_S = 0.25 -- vehicle->GE push interval ONLY when Watch AI logging is active
local MU_POLL_INTERVAL_S = 0.25 -- live surface friction check interval (s) for tarmac/gravel/ice transitions
local MU_REBUILD_REL = 0.10     -- rebuild speed profile when smoothed mu shifts by >= 10%
local MU_EMA_TAU = 1.5          -- slow EMA time constant (s) to filter transient tire-load mu dips on tarmac
local MU_SNAP_REL = 0.20        -- snap muSmooth immediately on real surface changes (>= 20%, e.g. tarmac <-> gravel)

local active = false
local telemetryEnabled = false
local telemetryTimer = 0.0
local savedGearboxMode = nil
local wheelBase = 2.6
local wheelBaseMeasured = false
local frontWheels = {}
local rolloverALat = nil       -- optional lateral accel cap (m/s^2) from SSF = T/(2*hCG)
local kFrontBase = K_FRONT_SLIP -- front-axle slip compliance at MU_SLIP_REF (rad / (m/s^2)), initialized from spawn wF
local maxSteerRad = MAX_STEER_RAD -- live-calibrated front-wheel lock angle (rad)
local vehicleMass = nil        -- total spawn mass (kg) from v.data.nodes
local aeroDownCoef = 0.0       -- learned C_L / m (1/m): aero downforce accel = aeroDownCoef * v^2
local muLogged = false
local lastMu = 1.0
local muSmooth = nil
local muPollTimer = 0.0
local lastSteer = 0.0
local betaEma = 0.0
local curIdx = 1
local needFullSearch = true
local currentABrk = 7.5
local currentThrottleCap = 1.0
local pathAge = 0.0
local obstaclesAge = 0.0

-- Active path: { {x, y, z, k, rL, rR, s, v}, ... }
local path = nil
local params = {
  aggression = 1.0,
  frictionMult = 1.05,
  speedCap = 200.0,
  avoidCars = true,
  debugDraw = 'off',
}
-- Nearby vehicle positions in game frame: { {x, y, z, vx, vy}, ... }
local obstacles = nil

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function driveCar(steering, throttle, brake, pbrake)
  if not (input and input.event) then return end
  input.event('steering', steering, 'FILTER_AI', nil, nil, nil, 'ai')
  input.event('throttle', throttle, 'FILTER_AI', nil, nil, nil, 'ai')
  input.event('brake', brake, 'FILTER_AI', nil, nil, nil, 'ai')
  input.event('parkingbrake', pbrake or 0, 'FILTER_AI', nil, nil, nil, 'ai')
end

local function measureVehicleGeometry()
  wheelBaseMeasured = true
  frontWheels = {}
  rolloverALat = nil
  kFrontBase = K_FRONT_SLIP
  vehicleMass = nil

  -- Sum spawn mass from JBeam node table (matches BeamNG input.lua / esc.lua).
  local vd = rawget(_G, 'v')
  if vd and vd.data and type(vd.data.nodes) == 'table' then
    local mSum = 0.0
    for _, nd in pairs(vd.data.nodes) do
      if type(nd) == 'table' and type(nd.nodeWeight) == 'number' and nd.nodeWeight > 0 then
        mSum = mSum + nd.nodeWeight
      end
    end
    if mSum > 200.0 then vehicleMass = mSum end
  end

  if not (wheels and wheels.wheels and obj and obj.getNodePosition and obj.getDirectionVector) then
    return
  end
  local dir = obj:getDirectionVector()
  local up = obj.getDirectionVectorUp and obj:getDirectionVectorUp() or vec3(0, 0, 1)
  if not dir then return end
  -- Rightward unit vector in vehicle plane (dir x up).
  local rx = dir.y * up.z - dir.z * up.y
  local ry = dir.z * up.x - dir.x * up.z
  local rz = dir.x * up.y - dir.y * up.x
  local rLen = math.sqrt(rx * rx + ry * ry + rz * rz)
  if rLen > 1e-4 then rx, ry, rz = rx / rLen, ry / rLen, rz / rLen else rx, ry, rz = 1, 0, 0 end

  local minD, maxD = math.huge, -math.huge
  local minR, maxR = math.huge, -math.huge
  local wList = {}
  for _, wd in pairs(wheels.wheels) do
    if wd and wd.node1 ~= nil then
      local p1 = obj:getNodePosition(wd.node1)
      local p2 = wd.node2 ~= nil and obj:getNodePosition(wd.node2) or nil
      if p1 then
        local mx = p2 and (0.5 * (p1.x + p2.x)) or p1.x
        local my = p2 and (0.5 * (p1.y + p2.y)) or p1.y
        local mz = p2 and (0.5 * (p1.z + p2.z)) or p1.z
        local d = mx * dir.x + my * dir.y + mz * dir.z
        local lat = mx * rx + my * ry + mz * rz
        if d < minD then minD = d end
        if d > maxD then maxD = d end
        if lat < minR then minR = lat end
        if lat > maxR then maxR = lat end
        wList[#wList + 1] = { wd = wd, d = d, mx = mx, my = my, mz = mz, rad = wd.radius or 0.32 }
      end
    end
  end

  local span = maxD - minD
  if span > 1.2 and span < 6.0 then
    wheelBase = span
  end
  local midD = 0.5 * (minD + maxD)
  for i = 1, #wList do
    if wList[i].d >= midD + 0.1 * wheelBase then
      frontWheels[#frontWheels + 1] = wList[i].wd
    end
  end

  -- Exact 3D CoG relative to obj:getPosition() -> Static Stability Factor (rollover cap) & front weight prior.
  if obj.calcCenterOfGravityRel and #wList >= 2 then
    local okCog, cog = pcall(obj.calcCenterOfGravityRel, obj, false)
    if okCog and cog and type(cog.x) == 'number' then
      local hSum, hCnt = 0.0, 0
      for i = 1, #wList do
        local w = wList[i]
        local cpx = w.mx - up.x * w.rad
        local cpy = w.my - up.y * w.rad
        local cpz = w.mz - up.z * w.rad
        local h = (cog.x - cpx) * up.x + (cog.y - cpy) * up.y + (cog.z - cpz) * up.z
        if h > 0.1 and h < 3.5 then
          hSum = hSum + h
          hCnt = hCnt + 1
        end
      end
      local trackW = maxR - minR
      if hCnt >= 2 and trackW > 0.8 and trackW < 3.5 then
        local hCG = hSum / hCnt
        local ssf = trackW / (2.0 * hCG)
        rolloverALat = ssf * G * SSF_SAFETY
      end
      if span > 1.2 and span < 6.0 then
        local cogD = cog.x * dir.x + cog.y * dir.y + cog.z * dir.z
        local wF = clamp((cogD - minD) / span, 0.30, 0.70)
        kFrontBase = clamp(K_FRONT_SLIP * (wF / 0.50), 0.0045, 0.0135)
      end
    end
  end
end

local function updateOnlineCalibration(speed, up, steerStep)
  -- 1. Online MAX_STEER_RAD calibration from live steered front-wheel angle (works on all vehicles).
  if #frontWheels > 0 and obj and obj.nodeVecPlanarCosRightForward and math.abs(steerStep) < 0.06 then
    local u = nil
    local vd = rawget(_G, 'v')
    local lockDeg = vd and vd.data and vd.data.input and vd.data.input.steeringWheelLock
    if electrics and electrics.values and type(electrics.values.steering) == 'number' and type(lockDeg) == 'number' and lockDeg > 10 then
      u = electrics.values.steering / lockDeg
    elseif input and type(input.steering) == 'number' then
      u = input.steering
    end
    if u and math.abs(u) > 0.15 then
      local angSum, angCnt = 0.0, 0
      for i = 1, #frontWheels do
        local wd = frontWheels[i]
        if wd and wd.node1 ~= nil and wd.node2 ~= nil then
          local cosA = obj:nodeVecPlanarCosRightForward(wd.node1, wd.node2)
          if type(cosA) == 'number' and cosA == cosA then
            local a = math.acos(clamp(cosA, -1.0, 1.0))
            if a > 1.5708 then a = math.pi - a end
            if a > 0.03 and a < 1.35 then
              angSum = angSum + a
              angCnt = angCnt + 1
            end
          end
        end
      end
      if angCnt > 0 then
        local est = clamp((angSum / angCnt) / math.abs(u), 0.25, 1.10)
        maxSteerRad = maxSteerRad + 0.08 * (est - maxSteerRad)
      end
    end
  end

  -- 2. Online aero downforce coefficient C_L / m from C++ net aerodynamic forces.
  if vehicleMass and speed > 15.0 and obj and obj.calcTotalAeroForces and up then
    local fAero = obj:calcTotalAeroForces()
    if fAero and type(fAero.x) == 'number' then
      local fDown = -(fAero.x * up.x + fAero.y * up.y + fAero.z * up.z)
      local sample = clamp(fDown / (vehicleMass * speed * speed), 0.0, 0.025)
      aeroDownCoef = aeroDownCoef + 0.04 * (sample - aeroDownCoef)
    end
  end
end

local function readRawMu()
  local raw = (obj and obj.getStaticFrictionCoef and obj:getStaticFrictionCoef()) or nil
  if type(raw) ~= 'number' or raw ~= raw or raw <= 0 then return nil end
  return clamp(raw, 0.08, 2.5)
end

local function updateMuSmooth(dt)
  local raw = readRawMu()
  if not raw then return muSmooth or 1.0 end
  if not muSmooth then
    muSmooth = raw
  elseif math.abs(raw - muSmooth) >= muSmooth * MU_SNAP_REL then
    muSmooth = raw
  elseif dt and dt > 0 then
    local alpha = clamp(dt / MU_EMA_TAU, 0.0, 1.0)
    muSmooth = muSmooth + alpha * (raw - muSmooth)
  end
  return muSmooth
end

-- Compute forward-backward friction-circle target speeds along `path` using the car's live tire grip.
local function rebuildSpeeds()
  if not path or #path < 2 then return end
  if not wheelBaseMeasured then measureVehicleGeometry() end
  local n = #path
  local mu = updateMuSmooth(0)
  local skill = clamp(params.aggression or 1.0, SKILL_MIN, SKILL_MAX)
  lastMu = mu
  local aLat = mu * G * BASE_GRIP * skill
  if rolloverALat and rolloverALat < aLat then
    aLat = rolloverALat
  end
  if not muLogged and log then
    muLogged = true
    local kFrontEff = kFrontBase * clamp(MU_SLIP_REF / math.max(mu, 0.45), 0.75, 2.4)
    log('I', 'earthRally', string.format(
      'earthRallyDriver: rawMu=%.3f skill=%.2f aLat=%.2f m/s2 (%.2f g) ssfCap=%s kF=%.4f aero=%.5f',
      mu, skill, aLat, aLat / G, rolloverALat and string.format('%.2f', rolloverALat) or 'off', kFrontEff, aeroDownCoef))
  end
  local aBrk = aLat * 0.90
  currentABrk = math.max(0.8, aBrk)
  local skillFrac = (skill - SKILL_MIN) / (SKILL_MAX - SKILL_MIN)
  currentThrottleCap = THROTTLE_CAP_MIN + (1.0 - THROTTLE_CAP_MIN) * skillFrac
  local aAcc = math.min(aLat * 1.10, 14.0) * currentThrottleCap
  local topV = math.max(5.0, math.min(params.speedCap or 200.0, 80.0))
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
  local aeroGain = aeroDownCoef > 1e-6 and (aLat * (aeroDownCoef / G)) or 0.0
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
            local unload = clamp(v2Nom * kVert / G, 0.0, 0.30)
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

  -- Backward braking pass (far end keeps its corner-limited speed, never brakes to 0 on rolling windows).
  -- Downhill (sinTheta < 0) reduces net braking decel by |G * sinTheta|; uphill gets a modest capped bonus.
  for i = n - 1, 1, -1 do
    local ds = math.max(0.1, path[i + 1].s - path[i].s)
    local bBase = aBrk * gripLeftMid(i, v2[i + 1])
    local sGrade = sinTheta[i]
    local b = bBase
    if sGrade < 0.0 then
      b = math.max(math.min(1.0, bBase * 0.5), bBase + G * sGrade)
    elseif sGrade > 0.0 then
      b = bBase + 0.5 * G * sGrade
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
      a = math.max(math.min(0.5, aBase), aBase - G * sGrade)
    elseif sGrade < 0.0 then
      a = aBase - G * sGrade
    end
    v2[i + 1] = math.min(v2[i + 1], v2[i] + 2.0 * ds * a)
  end

  for i = 1, n do
    path[i].v = math.sqrt(math.max(0.0, v2[i]))
  end
end

-- Sample interpolated curvature and target speed at arc-length `targetS` along `path`.
local function sampleAtS(startIdx, targetS)
  local n = #path
  local i = clamp(startIdx, 1, n - 1)
  while i < n - 1 and path[i + 1].s < targetS do i = i + 1 end
  while i > 1 and path[i].s > targetS do i = i - 1 end
  local a, b = path[i], path[i + 1]
  local span = b.s - a.s
  local t = span > 1e-4 and clamp((targetS - a.s) / span, 0, 1) or 0
  local k = a.k + t * (b.k - a.k)
  local v = a.v + t * (b.v - a.v)
  return k, v
end

-- Project any point (px, py) onto `path` near `hintIdx` (falls back to global search if far away).
-- When `fx, fy` (unit heading) is given, penalizes opposite-heading segments so switchback return legs
-- can never hijack projection and trigger a sudden U-turn.
local function projectPoint(px, py, hintIdx, forceFull, fx, fy)
  local n = #path
  local bestI, bestT, bestD2, bestScore = clamp(hintIdx or 1, 1, n - 1), 0, math.huge, math.huge
  local lo = math.max(1, bestI - 3)
  local hi = math.min(n - 1, bestI + 16)

  local function searchRange(iStart, iEnd)
    for i = iStart, iEnd do
      local a, b = path[i], path[i + 1]
      local abx, aby = b.x - a.x, b.y - a.y
      local l2 = abx * abx + aby * aby
      local t = l2 > 1e-6 and clamp(((px - a.x) * abx + (py - a.y) * aby) / l2, 0, 1) or 0
      local cx, cy = a.x + t * abx, a.y + t * aby
      local dx, dy = px - cx, py - cy
      local d2 = dx * dx + dy * dy
      local score = d2
      if fx and fy and l2 > 1e-6 then
        local invL = 1.0 / math.sqrt(l2)
        local dot = (abx * invL) * fx + (aby * invL) * fy
        if dot < 0.2 then
          score = score + 400.0 + (0.2 - dot) * 400.0
        end
      end
      if score < bestScore then
        bestScore, bestD2, bestI, bestT = score, d2, i, t
      end
    end
  end

  if forceFull then
    searchRange(1, n - 1)
  else
    searchRange(lo, hi)
    if bestD2 > 225 then -- > 15 m away: search full path
      searchRange(1, n - 1)
    end
  end

  local a, b = path[bestI], path[bestI + 1]
  local cx = a.x + bestT * (b.x - a.x)
  local cy = a.y + bestT * (b.y - a.y)
  local abx, aby = b.x - a.x, b.y - a.y
  local segLen = math.sqrt(abx * abx + aby * aby)
  local tx, ty = segLen > 1e-6 and (abx / segLen) or 1, segLen > 1e-6 and (aby / segLen) or 0
  local sAt = a.s + bestT * (b.s - a.s)
  local rL = a.rL + bestT * (b.rL - a.rL)
  local rR = a.rR + bestT * (b.rR - a.rR)
  return cx, cy, tx, ty, sAt, rL, rR, bestI, bestD2
end

local function projectToPath(px, py, fx, fy)
  local cx, cy, tx, ty, sAt, rL, rR, idx = projectPoint(px, py, curIdx, needFullSearch, fx, fy)
  needFullSearch = false
  curIdx = idx
  return cx, cy, tx, ty, sAt, rL, rR
end

-- Path-Frenet obstacle check (works around corners, covers traffic + finished rivals via mapmgr.objects).
-- Returns lateral shift (m, positive = right) and optional speed cap (m/s, down to 0 for parked cars).
local function checkObstacles(carS, carLat, vFwd, rL, rR)
  if not params.avoidCars then return 0.0, nil end
  local selfId = obj and obj.getId and obj:getId() or nil
  local list = nil
  if mapmgr and type(mapmgr.objects) == 'table' then
    list = {}
    for oid, o in pairs(mapmgr.objects) do
      if oid ~= selfId and o and o.pos then
        local ov = o.vel
        list[#list + 1] = {
          x = o.pos.x,
          y = o.pos.y,
          vx = ov and ov.x or 0,
          vy = ov and ov.y or 0,
        }
      end
    end
  end
  if (not list or #list == 0) and obstacles and #obstacles > 0 then
    list = obstacles
  end
  if not list or #list == 0 then return 0.0, nil end

  local latShift = 0.0
  local bestAlong = math.huge
  local capV = nil
  local halfCar = 1.05
  local maxLeftShift = -math.max(0.0, (rL or 2.5) - halfCar)
  local maxRightShift = math.max(0.0, (rR or 2.5) - halfCar)

  for i = 1, #list do
    local o = list[i]
    local ocx, ocy, otx, oty, oS, _, _, _, oD2 = projectPoint(o.x, o.y, curIdx, false)
    if oD2 < 100 then -- within 10 m of our path corridor
      local along = oS - carS
      if along > -4.0 and along < AVOID_DIST_MAX then
        local onx, ony = oty, -otx
        local oLat = (o.x - ocx) * onx + (o.y - ocy) * ony -- obstacle rightward offset from path
        local rightRel = oLat - carLat
        local oSpd = math.max(0.0, (o.vx or 0) * otx + (o.vy or 0) * oty)
        local stopDist = math.max(0.0, vFwd * vFwd - oSpd * oSpd) / (2.0 * currentABrk * 0.75) + AVOID_STOP_GAP + 6.0
        local checkDist = math.min(AVOID_DIST_MAX, math.max(20.0, stopDist))

        if along < checkDist and math.abs(rightRel) < AVOID_LAT_MAX then
          local distKey = math.abs(along)
          if distKey < bestAlong then
            bestAlong = distKey
            -- Pick the side we are already biased toward unless it lacks clearance and the other side has more room.
            local roomRight = maxRightShift - oLat
            local roomLeft = oLat - maxLeftShift
            local wantRight = rightRel < 0
            if wantRight and roomRight < 2.1 and roomLeft > roomRight then
              wantRight = false
            elseif (not wantRight) and roomLeft < 2.1 and roomRight > roomLeft then
              wantRight = true
            end
            local targetLat = wantRight and (oLat + AVOID_LAT_MAX) or (oLat - AVOID_LAT_MAX)
            latShift = clamp(targetLat, maxLeftShift, maxRightShift)
          end
          -- Judge clearance on CURRENT lateral separation (never the requested shift) so braking starts
          -- immediately when a car is dead ahead and only releases once we have actually moved clear.
          local cleared = math.abs(rightRel) >= 2.3
          if along > 0.0 and (not cleared or along < AVOID_STOP_GAP + 2.0) then
            local remDist = math.max(0.0, along - AVOID_STOP_GAP)
            local safeV = math.sqrt(math.max(0.0, oSpd * oSpd + 2.0 * currentABrk * 0.75 * remDist))
            if not capV or safeV < capV then capV = safeV end
          end
        end
      end
    end
  end
  return latShift, capV
end

local function drawDebug()
  if params.debugDraw == 'off' or not path or #path < 2 then return end
  local proxy = obj and obj.debugDrawProxy
  if not (proxy and proxy.drawLine) then return end
  local cGreen = color(40, 220, 80, 220)
  local cYellow = color(245, 200, 40, 220)
  local cRed = color(235, 50, 50, 220)
  local startI = math.max(1, curIdx - 1)
  local endI = math.min(#path - 1, curIdx + 35)
  for i = startI, endI do
    local a, b = path[i], path[i + 1]
    local col = cGreen
    if b.v < a.v - 0.8 then
      col = cRed
    elseif math.abs(a.k) > 0.012 then
      col = cYellow
    end
    proxy:drawLine(vec3(a.x, a.y, a.z + 0.35), vec3(b.x, b.y, b.z + 0.35), col)
  end
end

local function pushTelemetry(dt, thr, brk, str, pbrk, psiE, eY, kRef, vTgt, sAt, pathLen, rL, rR, avoidCap, avoidShift)
  if not telemetryEnabled then return end
  telemetryTimer = telemetryTimer + dt
  if telemetryTimer < TELEMETRY_INTERVAL_S then return end
  telemetryTimer = 0.0
  if not (obj and obj.queueGameEngineLua) then return end
  local vid = (obj.getId and obj:getId()) or rawget(_G, 'objectId') or 0
  local dmg = (beamstate and type(beamstate.damage) == 'number') and beamstate.damage or 0
  local capStr = avoidCap and string.format('%.2f', avoidCap) or 'nil'
  obj:queueGameEngineLua(string.format(
    'if earthRally_main and earthRally_main.onDriverTelemetry then earthRally_main.onDriverTelemetry(%d,'
      .. '{thr=%.3f,brk=%.3f,str=%.3f,pbrk=%.0f,psiE=%.3f,eY=%.2f,k=%.4f,vTgt=%.2f,pathS=%.1f,pathLen=%.1f,'
      .. 'rL=%.2f,rR=%.2f,avoidCap=%s,avoidShift=%.2f,dmg=%.1f,mu=%.3f}) end',
    vid, thr or 0, brk or 0, str or 0, pbrk or 0, psiE or 0, eY or 0, kRef or 0, vTgt or 0,
    sAt or 0, pathLen or 0, rL or 0, rR or 0, capStr, avoidShift or 0, dmg, lastMu or 1.0))
end

function M.updateGFX(dt)
  if not active or not dt or dt <= 0 then return end
  pathAge = pathAge + dt
  obstaclesAge = obstaclesAge + dt
  if obstacles and obstaclesAge > OBSTACLE_TTL_S then
    obstacles = nil
  end
  if not path or #path < 2 or pathAge > PATH_TTL_S then
    local vel = obj and obj.getVelocity and obj:getVelocity()
    local spd = vel and math.sqrt(vel.x * vel.x + vel.y * vel.y) or 0
    local pb = spd < 2.0 and 1 or 0
    driveCar(0, 0, 0.6, pb)
    pushTelemetry(dt, 0, 0.6, 0, pb, 0, 0, 0, 0, 0, path and #path >= 2 and path[#path].s or 0, 0, 0, nil, 0)
    return
  end
  if not wheelBaseMeasured then measureVehicleGeometry() end

  -- Update smoothed surface friction and rebuild speed profile on real surface transitions.
  local curMu = updateMuSmooth(dt)
  muPollTimer = muPollTimer + dt
  if muPollTimer >= MU_POLL_INTERVAL_S then
    muPollTimer = 0.0
    if math.abs(curMu - lastMu) >= lastMu * MU_REBUILD_REL then
      rebuildSpeeds()
    end
  end

  local pos = obj.getFrontPosition and obj:getFrontPosition() or obj:getPosition()
  local vel = obj:getVelocity()
  local dir = obj:getDirectionVector()
  local up = obj:getDirectionVectorUp()
  if not (pos and vel and dir and up) then return end

  -- Upside-down guard: release controls and let rival.lua's flip respawn handle recovery.
  if up.z < 0.35 then
    driveCar(0, 0, 0, 0)
    return
  end

  local fLen = math.sqrt(dir.x * dir.x + dir.y * dir.y)
  if fLen < 1e-4 then return end
  local fx, fy = dir.x / fLen, dir.y / fLen
  local rx, ry = fy, -fx -- rightward unit vector in XY

  local vFwd = vel.x * fx + vel.y * fy
  local vLat = vel.x * rx + vel.y * ry
  local speed = math.max(0.0, vFwd)

  local cx, cy, tx, ty, sAt, rL, rR = projectToPath(pos.x, pos.y, fx, fy)
  -- Stop cleanly if the vehicle has reached the end of the active path without a fresh update.
  if sAt >= path[#path].s - 1.0 then
    local pb = speed < 2.0 and 1 or 0
    driveCar(0, 0, 0.6, pb)
    pushTelemetry(dt, 0, 0.6, 0, pb, 0, 0, 0, 0, sAt, path[#path].s, rL, rR, nil, 0)
    drawDebug()
    return
  end
  local nx, ny = ty, -tx -- path rightward unit normal

  -- Car's current rightward offset from the path, and path-Frenet obstacle avoidance.
  local carLat = (pos.x - cx) * nx + (pos.y - cy) * ny
  local avoidShift, avoidCap = checkObstacles(sAt, carLat, speed, rL, rR)

  -- Cross-track error (positive when target path + shift is to the RIGHT of front axle).
  local eY = -carLat + avoidShift

  -- Heading error (positive when path tangent points to the RIGHT of car heading).
  local psiE = math.atan2(tx * rx + ty * ry, tx * fx + ty * fy)

  -- Local curvature at front axle for yaw-rate feedback (no premature turn-in/exit kick),
  -- plus previewed curvature ahead for front-axle slip feedforward (compensates actuator/tire lag).
  local kHere, vHere = sampleAtS(curIdx, sAt)
  local curvLead = clamp(speed * LOOK_CURV_T, 2.0, 16.0)
  local kRef, _ = sampleAtS(curIdx, sAt + curvLead)

  -- Rightward yaw rate (BeamNG obj:getYawAngularVelocity() is already positive for RIGHT/CW turns).
  local yawRight = obj.getYawAngularVelocity and obj:getYawAngularVelocity() or 0.0
  local yawPath = speed * kHere

  -- High-passed body slip angle: removes steady-state cornering attitude (e.g. gravel slip)
  -- so steady cornering has zero countersteer bias while snap-oversteer transients are still caught.
  local betaRight = speed > 5.0 and math.atan2(vLat, speed) or 0.0
  local betaAlpha = clamp(dt / BETA_HP_TAU, 0.0, 1.0)
  betaEma = betaEma + betaAlpha * (betaRight - betaEma)
  local betaDyn = betaRight - betaEma
  local betaExcess = 0.0
  if betaDyn > BETA_DEADZONE then
    betaExcess = betaDyn - BETA_DEADZONE
  elseif betaDyn < -BETA_DEADZONE then
    betaExcess = betaDyn + BETA_DEADZONE
  end

  -- Front-axle Stanley psiE already equals L*k - alpha_r in steady state, so delta_req = psiE + alpha_f.
  -- Do NOT add kinematic Ackermann atan(L*kRef) (that double-counts L*k); only feed forward front-axle
  -- tire slip compliance alpha_f = (m*l_r / (L*C_f)) * v^2 * kRef, scaled by 1/mu for loose surfaces.
  local muScale = clamp(MU_SLIP_REF / math.max(lastMu, 0.45), 0.75, 2.4)
  local alphaFrontFF = clamp(kFrontBase * muScale * speed * speed * kRef, -0.35, 0.35)

  -- Augmented high-speed racing Stanley control law (radians, positive = steer RIGHT).
  local delta = psiE
    + math.atan2(K_CTE * eY, speed + V_SOFT)
    + alphaFrontFF
    + K_YAW * (yawPath - yawRight)
    + K_BETA * betaExcess

  local steerCmd = clamp(delta / maxSteerRad, -1.0, 1.0)
  local maxStep = STEER_RATE_LIMIT * dt
  local prevSteer = lastSteer
  steerCmd = clamp(steerCmd, prevSteer - maxStep, prevSteer + maxStep)
  lastSteer = steerCmd
  updateOnlineCalibration(speed, up, steerCmd - prevSteer)

  -- Longitudinal speed tracking with planned-deceleration feedforward + braking lookahead.
  local spdLead = math.max(4.0, speed * LOOK_SPEED_T)
  local _, vTarget = sampleAtS(curIdx, sAt + spdLead)
  local absPsi = math.abs(psiE)
  -- On ultra-tight hairpins (|k| > 0.08 or |psiE| > 14 deg), do not let the 4 m exit lookahead
  -- accelerate above the current station's corner limit before the car finishes rotating.
  if (absPsi > 0.25 or math.abs(kHere) > 0.08) and vHere < vTarget then
    vTarget = vHere
  end
  if avoidCap and avoidCap < vTarget then vTarget = avoidCap end
  if params.speedCap and params.speedCap < vTarget then vTarget = params.speedCap end

  -- Planned deceleration feedforward along the speed profile (scaled to ~14 m/s^2 full-pedal brake,
  -- capped at 0.65 so it trail-brakes smoothly instead of slamming 100% brake on turn-in),
  -- plus downhill gravity feedforward from vehicle pitch (dir.z = sin(pitch) < 0 when nose-down).
  local aPlan = (vTarget * vTarget - vHere * vHere) / (2.0 * spdLead)
  local brakeFF = aPlan < -1.0 and clamp(-aPlan / 14.0, 0.0, 0.65) or 0.0
  local dv = vTarget - vFwd
  local pitchSin = clamp(dir.z or 0.0, -0.30, 0.30)
  if pitchSin < -0.02 and (brakeFF > 0.0 or dv < 0.1) then
    brakeFF = clamp(brakeFF + (-G * pitchSin / 14.0), 0.0, 0.75)
  end

  local throttle, brake, pbrake = 0.0, 0.0, 0.0
  if vTarget < 0.3 and vFwd < 0.5 then
    brake, pbrake = 0.6, 1.0
  elseif absPsi > 1.25 and speed > 2.0 then
    -- Severe heading error (spun sideways/backwards): cut throttle and stabilize instead of flooring into a bank.
    brake = 0.45
  elseif absPsi > 0.65 and speed > 4.0 then
    -- Tight switchback rotation guard: slow down when still >37 deg off-heading so full lock can rotate the car.
    brake = clamp((absPsi - 0.50) * 0.45, 0.10, 0.45)
  elseif brakeFF > 0.05 and dv < 0.1 then
    brake = clamp(brakeFF + math.max(0.0, -dv) * KP_BRAKE, 0.0, 1.0)
  elseif dv >= -0.3 then
    if math.abs(kHere) > 0.08 and absPsi > 0.25 and speed > 3.0 then
      -- Tight hairpin coast/roll phase: let the front tires rotate the car off-throttle until lined up for exit.
      throttle = 0.0
    else
      local thrCap = currentThrottleCap
      if absPsi > 0.35 and speed > 2.0 then
        thrCap = thrCap * clamp(1.0 - (absPsi - 0.35) / 0.45, 0.20, 1.0)
      end
      if math.abs(steerCmd) > 0.90 and absPsi > 0.25 and speed > 2.0 then
        thrCap = math.min(thrCap, 0.30)
      end
      throttle = clamp(0.15 + dv * KP_THROTTLE, 0.0, thrCap)
    end
  else
    brake = clamp(brakeFF * 0.5 + (-dv - 0.2) * KP_BRAKE, 0.0, 1.0)
  end

  driveCar(steerCmd, throttle, brake, pbrake)
  pushTelemetry(dt, throttle, brake, steerCmd, pbrake, psiE, eY, kRef, vTarget, sAt, path[#path].s, rL, rR, avoidCap, avoidShift)
  drawDebug()
end

-- Receive packed flat array {x, y, z, k, rL, rR, ...} (6 floats per station) from GE rival.lua.
function M.setPath(flat)
  if type(flat) ~= 'table' or #flat < 12 then return end
  local pts = {}
  local cumS = 0.0
  local count = 0
  for i = 1, #flat - 5, 6 do
    local x, y, z, k, rL, rR = flat[i], flat[i + 1], flat[i + 2], flat[i + 3], flat[i + 4], flat[i + 5]
    count = count + 1
    if count > 1 then
      local prev = pts[count - 1]
      cumS = cumS + math.sqrt((x - prev.x) ^ 2 + (y - prev.y) ^ 2)
    end
    pts[count] = { x = x, y = y, z = z, k = k or 0, rL = rL or 3.5, rR = rR or 3.5, s = cumS, v = 30.0 }
  end
  if count < 2 then return end
  path = pts
  curIdx = 1
  needFullSearch = true
  pathAge = 0.0
  muPollTimer = 0.0
  rebuildSpeeds()
end

function M.setParams(p)
  if type(p) ~= 'table' then return end
  local needRebuild = false
  if type(p.aggression) == 'number' and math.abs(p.aggression - params.aggression) >= 0.01 then
    params.aggression = p.aggression
    needRebuild = true
  end
  if type(p.speedCap) == 'number' and math.abs(p.speedCap - params.speedCap) >= 0.5 then
    params.speedCap = p.speedCap
    needRebuild = true
  end
  if type(p.avoidCars) == 'boolean' then params.avoidCars = p.avoidCars end
  if type(p.debugDraw) == 'string' then params.debugDraw = p.debugDraw end
  if needRebuild and path then rebuildSpeeds() end
end

-- Receive packed flat array {x, y, vx, vy, ...} (4 floats per obstacle).
function M.setObstacles(flat)
  if type(flat) ~= 'table' or #flat < 4 then
    obstacles = nil
    return
  end
  local out = {}
  for i = 1, #flat - 3, 4 do
    out[#out + 1] = { x = flat[i], y = flat[i + 1], vx = flat[i + 2], vy = flat[i + 3] }
  end
  obstacles = out
  obstaclesAge = 0.0
end

function M.setActive(on)
  local want = on == true
  if want == active then return end
  active = want
  if active then
    if ai and ai.setMode then ai.setMode('disabled') end
    if controller and controller.mainController then
      if savedGearboxMode == nil and electrics and electrics.values then
        savedGearboxMode = electrics.values.gearboxMode
      end
      if controller.mainController.setGearboxMode then
        controller.mainController.setGearboxMode('arcade')
      end
    end
    lastSteer = 0.0
    betaEma = 0.0
    curIdx = 1
    needFullSearch = true
    wheelBaseMeasured = false
    maxSteerRad = MAX_STEER_RAD
    aeroDownCoef = 0.0
    muLogged = false
    muSmooth = nil
    muPollTimer = 0.0
  else
    driveCar(0, 0, 0, 0)
    if savedGearboxMode ~= nil and controller and controller.mainController and controller.mainController.setGearboxMode then
      controller.mainController.setGearboxMode(savedGearboxMode)
    end
    savedGearboxMode = nil
    path = nil
    obstacles = nil
    lastSteer = 0.0
    betaEma = 0.0
    telemetryEnabled = false
    telemetryTimer = 0.0
  end
end

function M.setTelemetry(on)
  telemetryEnabled = on == true
  telemetryTimer = telemetryEnabled and TELEMETRY_INTERVAL_S or 0.0
end

function M.heartbeat()
  pathAge = 0.0
end

-- Apply an instantaneous forward launch at the current racing-line target speed (path[1].v),
-- scaled by `scale` (default 0.85) and optionally capped by `maxSpeed` (m/s).
function M.launchAtTargetSpeed(scale, maxSpeed)
  if not (path and #path >= 2 and obj and thrusters and type(thrusters.applyVelocity) == 'function') then
    return 0.0
  end
  local s = type(scale) == 'number' and clamp(scale, 0.0, 1.0) or 0.85
  local vTarget = (path[1] and path[1].v) or 0.0
  if type(maxSpeed) == 'number' and maxSpeed > 0.0 then
    vTarget = math.min(vTarget, maxSpeed)
  end
  local launchV = vTarget * s
  if launchV <= 1.0 then return 0.0 end
  local d = obj.getDirectionVector and obj:getDirectionVector() or nil
  if not d then return 0.0 end
  local v = obj.getVelocity and obj:getVelocity() or nil
  local curFwd = (v and d.dot and v:dot(d)) or (v and (v.x * d.x + v.y * d.y + v.z * d.z)) or 0.0
  local dv = launchV - clamp(curFwd, -5.0, launchV)
  if dv > 0.5 then
    local kickVec = vec3 and vec3(d.x * dv, d.y * dv, (d.z or 0) * dv)
      or { x = d.x * dv, y = d.y * dv, z = (d.z or 0) * dv }
    pcall(thrusters.applyVelocity, kickVec)
    return launchV
  end
  return 0.0
end

function M.isActive()
  return active
end

function M.onExtensionLoaded()
  active = false
  telemetryEnabled = false
  telemetryTimer = 0.0
  path = nil
  obstacles = nil
  lastSteer = 0.0
  betaEma = 0.0
  muSmooth = nil
  muPollTimer = 0.0
  wheelBaseMeasured = false
end

function M.onExtensionUnloaded()
  M.setActive(false)
end

function M.onReset()
  lastSteer = 0.0
  betaEma = 0.0
  muSmooth = nil
  muPollTimer = 0.0
  curIdx = 1
  needFullSearch = true
  wheelBaseMeasured = false
  if active and controller and controller.mainController and controller.mainController.setGearboxMode then
    controller.mainController.setGearboxMode('arcade')
  end
end

return M
