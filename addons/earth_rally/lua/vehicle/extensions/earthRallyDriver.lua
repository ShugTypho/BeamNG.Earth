-- Custom high-speed racing-line controller for BeamNG.Earth Rally.
-- Replaces stock ai.lua when Custom AI is enabled: tracks raceline.lua's 3D trajectory directly
-- using an augmented high-speed Stanley controller (front-axle Stanley + front-axle slip
-- feedforward + yaw-rate & transient slip-angle damping) and a vehicle-side forward-backward
-- friction-circle speed planner scaled by the car's real static friction coefficient.
-- Sends commands with source = 'ai' so earthRallyAssist.lua (per-axle threshold braking & TC)
-- composes cleanly on top with zero physics hacks.

local M = {}

local function loadSub(name)
  local ok, mod = pcall(require, 'earthRallyDriver/' .. name)
  if ok then return mod end
  return require('extensions/earthRallyDriver/' .. name)
end

local calibration = loadSub('calibration')
local speedplan = loadSub('speedplan')
local navigation = loadSub('navigation')
local overtake = loadSub('overtake')

local CFG = {
  G = 9.81,
  BASE_GRIP = 0.70,               -- BeamNG obj:getStaticFrictionCoef() is raw contact-patch static mu (~1.5 on sport tires -> ~1.05 g whole-car)
  SKILL_MIN = 0.60,               -- lowest Custom AI difficulty multiplier (Easy)
  SKILL_MAX = 1.00,               -- highest Custom AI difficulty multiplier (Pro; no Alien until headroom proven)
  THROTTLE_CAP_MIN = 0.75,        -- pedal throttle ceiling at SKILL_MIN (scales linearly to 1.0 at SKILL_MAX)
  MAX_STEER_RAD = 0.56,           -- default front-wheel lock angle (rad, ~32 deg; refined online via nodeVecPlanarCosRightForward)
  STEER_RATE_LIMIT = 8.0,         -- normalized steer units / sec (chatter guard above FILTER_AI's 4.0*rateMult smoother)
  K_CTE = 2.4,                    -- Stanley cross-track gain
  V_SOFT = 6.0,                   -- Stanley low-speed softening (m/s)
  K_FRONT_SLIP = 0.0082,          -- nominal front-axle slip compliance (rad / (m/s^2), ~4.6 deg/g on tarmac; scaled by wF and 1/mu)
  MU_SLIP_REF = 1.40,             -- reference contact-patch static friction coef for K_FRONT_SLIP (tarmac ~1.4-1.5, gravel ~0.6-0.9)
  SSF_SAFETY = 0.80,              -- keep lateral accel <= 80% of Static Stability Factor T/(2*hCG) to prevent tall-vehicle rollovers
  K_YAW = 0.14,                   -- yaw-rate damping gain (rad / (rad/s))
  K_BETA = 0.30,                  -- transient excess body slip-angle countersteer gain (high-passed, zero steady-state bias)
  BETA_DEADZONE = math.rad(2.0),  -- ignore small slip transients <= 2.0 deg; catch snap oversteer early
  BETA_HP_TAU = 0.60,             -- high-pass filter time constant (s) separating steady cornering slip from snap oversteer
  LOOK_CURV_T = 0.18,             -- curvature feedforward preview time (s)
  LOOK_SPEED_T = 0.25,            -- speed-profile braking preview time (s)
  KP_THROTTLE = 0.45,             -- throttle proportional gain (1 / (m/s))
  KP_BRAKE = 0.32,                -- brake proportional gain (1 / (m/s))
  AVOID_DIST_MAX = 120.0,         -- max path-s lookahead for car avoidance (m)
  AVOID_LAT_MAX = 2.6,            -- lateral overlap threshold for car avoidance (m)
  AVOID_STOP_GAP = 7.5,           -- bumper-to-bumper safety gap for stopped cars (m)
  FOLLOW_COAST_LO = -0.5,         -- dv (m/s) below which gentle trailing brake begins while avoid-limited
  FOLLOW_COAST_HI = 0.2,          -- dv (m/s) above which gentle trailing throttle resumes while avoid-limited
  PATH_TTL_S = 8.0,               -- expire stale paths if GE stops heartbeating/updating (s)
  OBSTACLE_TTL_S = 1.5,           -- expire stale GE obstacle snapshots (s)
  TELEMETRY_INTERVAL_S = 0.25,    -- vehicle->GE push interval ONLY when Watch AI logging is active
  MU_POLL_INTERVAL_S = 0.25,      -- live surface friction check interval (s) for tarmac/gravel/ice transitions
  MU_REBUILD_REL = 0.10,          -- rebuild speed profile when smoothed mu shifts by >= 10%
  MU_EMA_TAU = 1.5,               -- slow EMA time constant (s) to filter transient tire-load mu dips on tarmac
  MU_SNAP_REL = 0.20,             -- snap muSmooth immediately on real surface changes (>= 20%, e.g. tarmac <-> gravel)
}

local st = {
  active = false,
  telemetryEnabled = false,
  telemetryTimer = 0.0,
  savedGearboxMode = nil,
  wheelBase = 2.6,
  wheelBaseMeasured = false,
  frontWheels = {},
  rolloverALat = nil,             -- optional lateral accel cap (m/s^2) from SSF = T/(2*hCG)
  kFrontBase = CFG.K_FRONT_SLIP,  -- front-axle slip compliance at MU_SLIP_REF (rad / (m/s^2)), initialized from spawn wF
  maxSteerRad = CFG.MAX_STEER_RAD, -- live-calibrated front-wheel lock angle (rad)
  vehicleMass = nil,              -- total spawn mass (kg) from v.data.nodes
  aeroDownCoef = 0.0,             -- learned C_L / m (1/m): aero downforce accel = aeroDownCoef * v^2
  muLogged = false,
  lastMu = 1.0,
  muSmooth = nil,
  muPollTimer = 0.0,
  lastSteer = 0.0,
  betaEma = 0.0,
  curIdx = 1,
  needFullSearch = true,
  currentABrk = 7.5,
  currentThrottleCap = 1.0,
  pathAge = 0.0,
  obstaclesAge = 0.0,
  launchTimer = 0.0,
  -- Active path: { {x, y, z, k, rL, rR, s, v}, ... }
  path = nil,
  tailK = 0.0,
  params = {
    aggression = 1.0,
    frictionMult = 1.05,
    speedCap = 200.0,
    paceScale = 1.0,
    boostAccel = 0.0,
    avoidCars = true,
    debugDraw = 'off',
  },
  -- Nearby vehicle positions in game frame: { {x, y, z, vx, vy}, ... }
  obstacles = nil,
  -- Multi-rival tactical overtaking state (RACELINE / TRAILING / OVERTAKING / MERGING + C2 quintic)
  overtake = overtake.newState(),
}

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function driveCar(steering, throttle, brake, pbrake)
  if not (input and input.event) then return end
  input.event('steering', steering, 'FILTER_DIRECT', nil, nil, nil, 'ai')
  input.event('throttle', throttle, 'FILTER_DIRECT', nil, nil, nil, 'ai')
  input.event('brake', brake, 'FILTER_DIRECT', nil, nil, nil, 'ai')
  input.event('parkingbrake', pbrake or 0, 'FILTER_DIRECT', nil, nil, nil, 'ai')
end

local function drawDebug()
  if st.params.debugDraw == 'off' or not st.path or #st.path < 2 then return end
  local proxy = obj and obj.debugDrawProxy
  if not (proxy and proxy.drawLine) then return end
  local cGreen = color(40, 220, 80, 220)
  local cYellow = color(245, 200, 40, 220)
  local cRed = color(235, 50, 50, 220)
  local startI = math.max(1, st.curIdx - 1)
  local endI = math.min(#st.path - 1, st.curIdx + 35)
  for i = startI, endI do
    local a, b = st.path[i], st.path[i + 1]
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
  if not st.telemetryEnabled then return end
  st.telemetryTimer = st.telemetryTimer + dt
  if st.telemetryTimer < CFG.TELEMETRY_INTERVAL_S then return end
  st.telemetryTimer = 0.0
  if not (obj and obj.queueGameEngineLua) then return end
  local vid = (obj.getId and obj:getId()) or rawget(_G, 'objectId') or 0
  local dmg = (beamstate and type(beamstate.damage) == 'number') and beamstate.damage or 0
  local capStr = avoidCap and string.format('%.2f', avoidCap) or 'nil'
  obj:queueGameEngineLua(string.format(
    'if earthRally_main and earthRally_main.onDriverTelemetry then earthRally_main.onDriverTelemetry(%d,'
      .. '{thr=%.3f,brk=%.3f,str=%.3f,pbrk=%.0f,psiE=%.3f,eY=%.2f,k=%.4f,vTgt=%.2f,pathS=%.1f,pathLen=%.1f,'
      .. 'rL=%.2f,rR=%.2f,avoidCap=%s,avoidShift=%.2f,dmg=%.1f,mu=%.3f}) end',
    vid, thr or 0, brk or 0, str or 0, pbrk or 0, psiE or 0, eY or 0, kRef or 0, vTgt or 0,
    sAt or 0, pathLen or 0, rL or 0, rR or 0, capStr, avoidShift or 0, dmg, st.lastMu or 1.0))
end

function M.updateGFX(dt)
  if not st.active or not dt or dt <= 0 then return end
  st.pathAge = st.pathAge + dt
  st.obstaclesAge = st.obstaclesAge + dt
  if st.obstacles and st.obstaclesAge > CFG.OBSTACLE_TTL_S then
    st.obstacles = nil
  end
  if not st.path or #st.path < 2 or st.pathAge > CFG.PATH_TTL_S then
    local vel = obj and obj.getVelocity and obj:getVelocity()
    local spd = vel and math.sqrt(vel.x * vel.x + vel.y * vel.y) or 0
    local pb = spd < 2.0 and 1 or 0
    driveCar(0, 0, 0.6, pb)
    pushTelemetry(dt, 0, 0.6, 0, pb, 0, 0, 0, 0, 0, st.path and #st.path >= 2 and st.path[#st.path].s or 0, 0, 0, nil, 0)
    return
  end
  if not st.wheelBaseMeasured then calibration.measureVehicleGeometry(st, CFG) end

  -- Update smoothed surface friction and rebuild speed profile on real surface transitions.
  local curMu = calibration.updateMuSmooth(st, CFG, dt)
  st.muPollTimer = st.muPollTimer + dt
  if st.muPollTimer >= CFG.MU_POLL_INTERVAL_S then
    st.muPollTimer = 0.0
    if math.abs(curMu - st.lastMu) >= st.lastMu * CFG.MU_REBUILD_REL then
      speedplan.rebuildSpeeds(st, CFG, calibration)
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

  local cx, cy, tx, ty, sAt, rL, rR = navigation.projectToPath(st, pos.x, pos.y, fx, fy)
  -- Stop cleanly if the vehicle has reached the end of the active path without a fresh update.
  if sAt >= st.path[#st.path].s - 1.0 then
    local pb = speed < 2.0 and 1 or 0
    driveCar(0, 0, 0.6, pb)
    pushTelemetry(dt, 0, 0.6, 0, pb, 0, 0, 0, 0, sAt, st.path[#st.path].s, rL, rR, nil, 0)
    drawDebug()
    return
  end
  local nx, ny = ty, -tx -- path rightward unit normal

  -- Local curvature at front axle for yaw-rate feedback (no premature turn-in/exit kick),
  -- plus previewed curvature ahead for front-axle slip feedforward (compensates actuator/tire lag).
  local kHere, vHere = speedplan.sampleAtS(st.path, st.curIdx, sAt)
  local curvLead = clamp(speed * CFG.LOOK_CURV_T, 2.0, 16.0)
  local kRef, _ = speedplan.sampleAtS(st.path, st.curIdx, sAt + curvLead)

  -- Car's current rightward offset from the path, and C2 tactical overtaking / obstacle avoidance.
  local carLat = (pos.x - cx) * nx + (pos.y - cy) * ny
  local avoidShift, avoidDp, avoidDpp, avoidDppLead, avoidCap =
    overtake.update(st, CFG, navigation, speedplan, dt, sAt, carLat, speed, rL, rR, curvLead, pos.z, kHere)

  -- Cross-track error (positive when target path + smooth lateral shift is to the RIGHT of front axle).
  local eY = -carLat + avoidShift

  -- Heading error: keep raw road heading error `psiPath` separate from quintic lane-change angle
  -- `atan(avoidDp)` so brisk highway overtakes never falsely trip hairpin/spin longitudinal guards.
  local psiPath = math.atan2(tx * rx + ty * ry, tx * fx + ty * fy)
  local psiE = psiPath + math.atan(avoidDp)

  -- Rightward yaw rate (BeamNG obj:getYawAngularVelocity() is already positive for RIGHT/CW turns).
  local yawRight = obj.getYawAngularVelocity and obj:getYawAngularVelocity() or 0.0
  local kHereEff = kHere + avoidDpp
  local kRefEff = kRef + avoidDppLead
  local yawPath = speed * kHereEff

  -- High-passed body slip angle: removes steady-state cornering attitude (e.g. gravel slip)
  -- so steady cornering has zero countersteer bias while snap-oversteer transients are still caught.
  local betaRight = speed > 5.0 and math.atan2(vLat, speed) or 0.0
  local betaAlpha = clamp(dt / CFG.BETA_HP_TAU, 0.0, 1.0)
  st.betaEma = st.betaEma + betaAlpha * (betaRight - st.betaEma)
  local betaDyn = betaRight - st.betaEma
  local betaExcess = 0.0
  if betaDyn > CFG.BETA_DEADZONE then
    betaExcess = betaDyn - CFG.BETA_DEADZONE
  elseif betaDyn < -CFG.BETA_DEADZONE then
    betaExcess = betaDyn + CFG.BETA_DEADZONE
  end

  -- Front-axle Stanley psiE already equals L*k - alpha_r in steady state, so delta_req = psiE + alpha_f.
  -- Do NOT add kinematic Ackermann atan(L*kRef) (that double-counts L*k); only feed forward front-axle
  -- tire slip compliance alpha_f = (m*l_r / (L*C_f)) * v^2 * kRef, scaled by 1/mu for loose surfaces.
  local muScale = clamp(CFG.MU_SLIP_REF / math.max(st.lastMu, 0.45), 0.75, 2.4)
  local alphaFrontFF = clamp(st.kFrontBase * muScale * speed * speed * kRefEff, -0.35, 0.35)

  -- Augmented high-speed racing Stanley control law (radians, positive = steer RIGHT).
  local delta = psiE
    + math.atan2(CFG.K_CTE * eY, speed + CFG.V_SOFT)
    + alphaFrontFF
    + CFG.K_YAW * (yawPath - yawRight)
    + CFG.K_BETA * betaExcess

  local steerCmd = clamp(delta / st.maxSteerRad, -1.0, 1.0)
  local maxStep = CFG.STEER_RATE_LIMIT * dt
  local prevSteer = st.lastSteer
  steerCmd = clamp(steerCmd, prevSteer - maxStep, prevSteer + maxStep)
  st.lastSteer = steerCmd
  calibration.updateOnlineCalibration(st, speed, up, steerCmd - prevSteer)

  -- Longitudinal speed tracking with planned-deceleration feedforward + braking lookahead.
  local spdLead = math.max(4.0, speed * CFG.LOOK_SPEED_T)
  local _, vTarget = speedplan.sampleAtS(st.path, st.curIdx, sAt + spdLead)
  local absPsi = math.abs(psiPath)
  -- On ultra-tight hairpins (|k| > 0.08 or |psiE| > 14 deg), do not let the 4 m exit lookahead
  -- accelerate above the current station's corner limit before the car finishes rotating.
  if (absPsi > 0.25 or math.abs(kHere) > 0.08) and vHere < vTarget then
    vTarget = vHere
  end
  -- Off-line grip discount (A2RL): trim cornering speed ~8% when driving >1.2 m off the clean racing line.
  if math.abs(avoidShift) > 1.2 and math.abs(kHere) > 0.008 then
    vTarget = vTarget * 0.92
  end
  if st.params.paceScale and st.params.paceScale < 1.0 then vTarget = vTarget * st.params.paceScale end
  if st.params.speedCap and st.params.speedCap < vTarget then vTarget = st.params.speedCap end
  local vLine = vTarget
  local activeAvoidCap = overtake.smoothAvoidCap(st, CFG, dt, avoidCap, vLine, vFwd)
  local avoidLimited = activeAvoidCap ~= nil and activeAvoidCap < vTarget
  if avoidLimited then vTarget = activeAvoidCap end

  -- Planned deceleration feedforward along the unobstructed racing line (NOT avoidCap!)
  -- scaled to ~14 m/s^2 full-pedal brake, capped at 0.65 for smooth trail-braking,
  -- plus downhill gravity feedforward from vehicle pitch (dir.z = sin(pitch) < 0 when nose-down).
  local aPlan = (vLine * vLine - vHere * vHere) / (2.0 * spdLead)
  local brakeFF = aPlan < -1.0 and clamp(-aPlan / 14.0, 0.0, 0.65) or 0.0
  local dv = vTarget - vFwd
  local pitchSin = clamp(dir.z or 0.0, -0.30, 0.30)
  if pitchSin < -0.02 and (brakeFF > 0.0 or dv < 0.1) then
    brakeFF = clamp(brakeFF + (-CFG.G * pitchSin / 14.0), 0.0, 0.75)
  end
  -- When trailing traffic below the unobstructed corner limit, suppress racing-line brakeFF
  -- so it cannot slam 0.65 brake at dv ~ 0 and pre-empt the smooth follow coast band.
  if avoidLimited and vFwd < vLine then brakeFF = 0.0 end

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
    brake = clamp(brakeFF + math.max(0.0, -dv) * CFG.KP_BRAKE, 0.0, 1.0)
  elseif avoidLimited and dv <= CFG.FOLLOW_COAST_HI then
    if dv < CFG.FOLLOW_COAST_LO then
      brake = clamp((CFG.FOLLOW_COAST_LO - dv) * CFG.KP_BRAKE, 0.0, 1.0)
    end
  elseif dv >= -0.3 then
    if math.abs(kHere) > 0.08 and absPsi > 0.25 and speed > 3.0 then
      -- Tight hairpin coast/roll phase: let the front tires rotate the car off-throttle until lined up for exit.
      throttle = 0.0
    else
      local thrCap = st.currentThrottleCap
      if absPsi > 0.35 and speed > 2.0 then
        thrCap = thrCap * clamp(1.0 - (absPsi - 0.35) / 0.45, 0.20, 1.0)
      end
      if math.abs(steerCmd) > 0.90 and absPsi > 0.25 and speed > 2.0 then
        thrCap = math.min(thrCap, 0.30)
      end
      local baseThr = avoidLimited
        and (0.10 + (dv - CFG.FOLLOW_COAST_HI) * CFG.KP_THROTTLE)
        or (0.15 + dv * CFG.KP_THROTTLE)
      throttle = clamp(baseThr, 0.0, thrCap)
    end
  else
    brake = clamp(brakeFF * 0.5 + (-dv - 0.2) * CFG.KP_BRAKE, 0.0, 1.0)
  end

  driveCar(steerCmd, throttle, brake, pbrake)
  if st.launchTimer > 0.0 then st.launchTimer = math.max(0.0, st.launchTimer - dt) end
  -- Always-active catch-up tailwind when >50 m behind player (never exceeds safe vLine or boosts while braking/traffic-limited).
  local bAcc = st.params.boostAccel or 0.0
  if bAcc > 0.05 and st.launchTimer <= 0.0 and (not avoidLimited) and brake == 0.0 and throttle > 0.5
    and vFwd < vLine - 0.5 and absPsi < 0.25 and thrusters and type(thrusters.applyAccel) == 'function' then
    pcall(thrusters.applyAccel, vec3 and vec3(dir.x * bAcc, dir.y * bAcc, (dir.z or 0) * bAcc) or { x = dir.x * bAcc, y = dir.y * bAcc, z = (dir.z or 0) * bAcc }, dt)
  end
  if calibration.updateBrakeCalibration(st, CFG, dt, speed, brake, kHere, pitchSin) then speedplan.rebuildSpeeds(st, CFG, calibration) end
  pushTelemetry(dt, throttle, brake, steerCmd, pbrake, psiE, eY, kRef, vTarget, sAt, st.path[#st.path].s, rL, rR, avoidCap, avoidShift)
  drawDebug()
end

-- Receive packed flat array {x, y, z, k, rL, rR, ...} (6 floats per station) from GE rival.lua.
-- Optional `tailK` (1/m) is the braking-discounted effective curvature beyond path[#path] for truncated tiles.
function M.setPath(flat, tailK)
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
  st.path = pts
  st.tailK = type(tailK) == 'number' and tailK > 0 and tailK or 0.0
  st.curIdx = 1
  st.needFullSearch = true
  st.pathAge = 0.0
  st.muPollTimer = 0.0
  overtake.onPathReset(st)
  speedplan.rebuildSpeeds(st, CFG, calibration)
end

function M.setParams(p)
  if type(p) ~= 'table' then return end
  local needRebuild = false
  if type(p.aggression) == 'number' and math.abs(p.aggression - st.params.aggression) >= 0.01 then
    st.params.aggression = p.aggression
    needRebuild = true
  end
  if type(p.speedCap) == 'number' and math.abs(p.speedCap - st.params.speedCap) >= 0.5 then
    st.params.speedCap = p.speedCap
    needRebuild = true
  end
  if type(p.paceScale) == 'number' then st.params.paceScale = clamp(p.paceScale, 0.35, 1.0) end
  if type(p.boostAccel) == 'number' then st.params.boostAccel = clamp(p.boostAccel, 0.0, 6.0) end
  if type(p.avoidCars) == 'boolean' then st.params.avoidCars = p.avoidCars end
  if type(p.debugDraw) == 'string' then st.params.debugDraw = p.debugDraw end
  if needRebuild and st.path then speedplan.rebuildSpeeds(st, CFG, calibration) end
end

-- Receive packed flat array {x, y, vx, vy, ...} (4 floats per obstacle).
function M.setObstacles(flat)
  if type(flat) ~= 'table' or #flat < 4 then
    st.obstacles = nil
    return
  end
  local out = {}
  for i = 1, #flat - 3, 4 do
    out[#out + 1] = { x = flat[i], y = flat[i + 1], vx = flat[i + 2], vy = flat[i + 3] }
  end
  st.obstacles = out
  st.obstaclesAge = 0.0
end

local function resetTransientState()
  st.lastSteer, st.betaEma, st.launchTimer = 0.0, 0.0, 0.0
  st.muSmooth, st.prevSpd, st.muPollTimer = nil, nil, 0.0
  st.curIdx, st.needFullSearch, st.wheelBaseMeasured = 1, true, false
  overtake.reset(st)
end

function M.setActive(on)
  local want = on == true
  if want == st.active then return end
  st.active = want
  if st.active then
    if ai and ai.setMode then ai.setMode('disabled') end
    if controller and controller.mainController then
      if st.savedGearboxMode == nil and electrics and electrics.values then
        st.savedGearboxMode = electrics.values.gearboxMode
      end
      if controller.mainController.setGearboxMode then
        controller.mainController.setGearboxMode('arcade')
      end
    end
    st.maxSteerRad = CFG.MAX_STEER_RAD
    st.aeroDownCoef, st.brkScale, st.lastBrkScale = 0.0, 1.0, 1.0
    st.muLogged = false
    resetTransientState()
  else
    driveCar(0, 0, 0, 0)
    if st.savedGearboxMode ~= nil and controller and controller.mainController and controller.mainController.setGearboxMode then
      controller.mainController.setGearboxMode(st.savedGearboxMode)
    end
    st.savedGearboxMode = nil
    st.path, st.tailK, st.obstacles = nil, 0.0, nil
    st.telemetryEnabled, st.telemetryTimer = false, 0.0
    resetTransientState()
  end
end

function M.setTelemetry(on)
  st.telemetryEnabled = on == true
  st.telemetryTimer = st.telemetryEnabled and CFG.TELEMETRY_INTERVAL_S or 0.0
end

function M.heartbeat()
  st.pathAge = 0.0
end

-- Smoothly accelerate to the racing-line target speed (path[1].v * scale, optionally capped by maxSpeed)
-- using BeamNG's timed thrusters.applyVelocity(targetVel, rampDt) so physics spreads the acceleration
-- over 0.25..1.0 s (same pattern as gameplay/traffic/vehicle.lua, avoiding 1-tick 1st-gear shock).
function M.launchAtTargetSpeed(scale, maxSpeed)
  if not (st.path and #st.path >= 2 and obj and thrusters and type(thrusters.applyVelocity) == 'function') then
    return 0.0
  end
  local s = type(scale) == 'number' and clamp(scale, 0.0, 1.0) or 0.85
  local vTarget = (st.path[1] and st.path[1].v) or 0.0
  if type(maxSpeed) == 'number' and maxSpeed > 0.0 then vTarget = math.min(vTarget, maxSpeed) end
  local launchV = vTarget * s
  if launchV <= 1.0 then return 0.0 end
  local d = obj.getDirectionVector and obj:getDirectionVector() or nil
  if not d then return 0.0 end
  local rampDt = clamp(launchV / 40.0, 0.25, 1.0)
  st.launchTimer = rampDt + 0.05
  pcall(thrusters.applyVelocity, vec3 and vec3(d.x * launchV, d.y * launchV, (d.z or 0) * launchV) or { x = d.x * launchV, y = d.y * launchV, z = (d.z or 0) * launchV }, rampDt)
  return launchV
end

function M.isActive()
  return st.active
end

function M.onExtensionLoaded()
  st.active, st.telemetryEnabled, st.telemetryTimer = false, false, 0.0
  st.path, st.tailK, st.obstacles = nil, 0.0, nil
  resetTransientState()
end

function M.onExtensionUnloaded()
  M.setActive(false)
end

function M.onReset()
  resetTransientState()
  if st.active and controller and controller.mainController and controller.mainController.setGearboxMode then
    controller.mainController.setGearboxMode('arcade')
  end
end

return M
