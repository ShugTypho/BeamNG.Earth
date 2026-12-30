-- Headless bicycle-model behavior tests for earthRallyDriver.lua.
-- Run with LuaJIT or lupa from repo root: luajit addons/earth_rally/tests/test_driver.lua

package.path = 'addons/earth_rally/lua/vehicle/extensions/?.lua;' .. package.path

local passed, failed = 0, 0
local function check(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    io.stderr:write('FAIL: ' .. tostring(msg) .. '\n')
  end
end

local function makeVec3(x, y, z)
  local v = { x = x or 0, y = y or 0, z = z or 0 }
  function v:dot(o) return self.x * o.x + self.y * o.y + self.z * o.z end
  function v:cross(o)
    return makeVec3(self.y * o.z - self.z * o.y, self.z * o.x - self.x * o.z, self.x * o.y - self.y * o.x)
  end
  function v:length() return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z) end
  return v
end
_G.vec3 = makeVec3
_G.FILTER_DIRECT = 1

-- Simple dynamic bicycle-model vehicle harness.
local car = { x = 0, y = 0, heading = 0, v = 0, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
local lastCmd = { steering = 0, throttle = 0, brake = 0, parkingbrake = 0 }

_G.input = {
  event = function(t, val)
    lastCmd[t] = val
  end,
}
_G.electrics = { values = { gearboxMode = 'realistic' } }
_G.controller = {
  mainController = {
    setGearboxMode = function(m) _G.electrics.values.gearboxMode = m end,
  },
}
_G.ai = { mode = 'disabled', setMode = function(m) _G.ai.mode = m end }
_G.wheels = {
  wheels = {
    [0] = { node1 = 1 },
    [1] = { node1 = 2 },
  },
}
_G.mapmgr = { objects = {} }
_G.obj = {
  getId = function() return 1 end,
  getPosition = function() return makeVec3(car.x, car.y, 0) end,
  getFrontPosition = function()
    return makeVec3(car.x + math.sin(car.heading) * (car.L * 0.5), car.y + math.cos(car.heading) * (car.L * 0.5), 0)
  end,
  getDirectionVector = function()
    local s = car.sinTheta or 0
    local c = math.sqrt(math.max(0, 1 - s * s))
    return makeVec3(math.sin(car.heading) * c, math.cos(car.heading) * c, s)
  end,
  getDirectionVectorUp = function() return makeVec3(0, 0, 1) end,
  getVelocity = function() return makeVec3(math.sin(car.heading) * car.v, math.cos(car.heading) * car.v, 0) end,
  getYawAngularVelocity = function() return car.yawRate end, -- positive = right/CW
  getStaticFrictionCoef = function() return car.mu end,
  getNodePosition = function(_, idx)
    local d = idx == 1 and (car.L * 0.5) or (-car.L * 0.5)
    return makeVec3(math.sin(car.heading) * d, math.cos(car.heading) * d, 0)
  end,
}

local driver = require('earthRallyDriver')

local function stepCar(dt, sinTheta, gripScale)
  local g = 9.81
  local maxAccel = car.mu * g * (gripScale or 1.0)
  local grade = sinTheta or car.sinTheta or 0
  local delta = lastCmd.steering * car.maxSteer
  local aLong = lastCmd.throttle * 6.0 - lastCmd.brake * maxAccel * 0.95 - lastCmd.parkingbrake * 4.0 - g * grade
  car.v = math.max(0, car.v + aLong * dt)
  local wantYaw = (car.v / car.L) * math.tan(delta)
  local maxYaw = car.v > 0.5 and (maxAccel / car.v) or 2.0
  car.yawRate = math.max(-maxYaw, math.min(maxYaw, wantYaw))
  car.heading = car.heading + car.yawRate * dt
  car.x = car.x + math.sin(car.heading) * car.v * dt
  car.y = car.y + math.cos(car.heading) * car.v * dt
end

local function makeArcPath(R, straightIn, straightOut, step)
  local flat = {}
  local pts = {}
  for y = 0, straightIn, step do pts[#pts + 1] = { 0, y, 0 } end
  local arcLen = R * (math.pi / 2)
  local nArc = math.max(4, math.floor(arcLen / step + 0.5))
  for i = 1, nArc do
    local a = i * (math.pi / 2) / nArc
    pts[#pts + 1] = { R - R * math.cos(a), straightIn + R * math.sin(a), 1 / R }
  end
  for x = step, straightOut, step do pts[#pts + 1] = { R + x, straightIn + R, 0 } end
  for _, p in ipairs(pts) do
    flat[#flat + 1] = p[1]; flat[#flat + 1] = p[2]; flat[#flat + 1] = 0
    flat[#flat + 1] = p[3]; flat[#flat + 1] = 3.5; flat[#flat + 1] = 3.5
  end
  return flat, pts
end

local function distToPolyline(px, py, pts)
  local best = math.huge
  for i = 1, #pts - 1 do
    local ax, ay = pts[i][1], pts[i][2]
    local bx, by = pts[i + 1][1], pts[i + 1][2]
    local abx, aby = bx - ax, by - ay
    local l2 = abx * abx + aby * aby
    local t = l2 > 1e-9 and math.max(0, math.min(1, ((px - ax) * abx + (py - ay) * aby) / l2)) or 0
    local dx, dy = px - (ax + t * abx), py - (ay + t * aby)
    local d = math.sqrt(dx * dx + dy * dy)
    if d < best then best = d end
  end
  return best
end

-- 1. R60 90-deg corner stays well inside 3.5 m road half-width and restores gearbox on deactivate.
driver.onExtensionLoaded()
driver.setParams({ aggression = 1.0, frictionMult = 1.0, speedCap = 60, avoidCars = true })
local flat60, pts60 = makeArcPath(60, 120, 120, 8)
car = { x = 0, y = 0, heading = 0, v = 30, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
driver.setActive(true)
check(_G.electrics.values.gearboxMode == 'arcade', 'switches gearbox to arcade')
driver.setPath(flat60)
local maxErr = 0
for step = 1, 800 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  stepCar(0.02)
  local d = distToPolyline(car.x, car.y, pts60)
  if d > maxErr then maxErr = d end
  if car.x > 140 then break end
end
check(maxErr < 2.0, string.format('R60 corner stays within 2.0 m of path (got %.2f m)', maxErr))
driver.setActive(false)
check(_G.electrics.values.gearboxMode == 'realistic', 'restores realistic gearbox on deactivate')

-- 2. Low grip (mu = 0.15) genuinely slows down instead of treating mu < 0.2 as 1.0 (200 m approach so braking is physically possible).
local flat60Long, pts60Long = makeArcPath(60, 200, 120, 8)
car = { x = 0, y = 0, heading = 0, v = 20, yawRate = 0, mu = 0.15, L = 2.6, maxSteer = 0.56 }
driver.setActive(true)
driver.setPath(flat60Long)
local lowErr = 0
for step = 1, 1400 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  stepCar(0.02)
  local d = distToPolyline(car.x, car.y, pts60Long)
  if d > lowErr then lowErr = d end
  if car.y > 220 and car.x > 40 then break end
end
check(lowErr < 3.5, string.format('low-grip mu=0.15 stays controlled (got %.2f m)', lowErr))

-- 3a. Stationary car on narrow straight: brakes to a full stop before collision.
local straight = {}
for y = 0, 200, 8 do
  straight[#straight + 1] = 0; straight[#straight + 1] = y; straight[#straight + 1] = 0
  straight[#straight + 1] = 0; straight[#straight + 1] = 1.1; straight[#straight + 1] = 1.1 -- narrow corridor forces stop
end
car = { x = 0, y = 0, heading = 0, v = 25, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
_G.mapmgr.objects = { [2] = { pos = makeVec3(0, 90, 0), vel = makeVec3(0, 0, 0) } }
driver.setPath(straight)
for _ = 1, 500 do
  driver.updateGFX(0.02)
  stepCar(0.02)
end
check(car.y < 88.0 and car.v < 0.5, string.format('stops before parked car on narrow road (y=%.1f, v=%.2f)', car.y, car.v))

-- 3b. Stationary car dead ahead on a full-width (3.5 m) road at 15, 25, 35 m/s: must never collide.
local wideStraight = {}
for y = 0, 220, 8 do
  wideStraight[#wideStraight + 1] = 0; wideStraight[#wideStraight + 1] = y; wideStraight[#wideStraight + 1] = 0
  wideStraight[#wideStraight + 1] = 0; wideStraight[#wideStraight + 1] = 3.5; wideStraight[#wideStraight + 1] = 3.5
end
for _, initV in ipairs({ 15, 25, 35 }) do
  car = { x = 0, y = 0, heading = 0, v = initV, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
  _G.mapmgr.objects = { [2] = { pos = makeVec3(0, 100, 0), vel = makeVec3(0, 0, 0) } }
  driver.setPath(wideStraight)
  local collided = false
  for _ = 1, 500 do
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.y - 100) < 3.5 and math.abs(car.x) < 2.0 then
      collided = true
      break
    end
  end
  check(not collided, string.format('no collision with parked car on 3.5 m road at %d m/s (x=%.2f, y=%.1f, v=%.1f)', initV, car.x, car.y, car.v))
end
_G.mapmgr.objects = {}

-- 4. Switchback: opposite return leg 8 m away does not cause a U-turn.
local sb = {}
for y = 0, 80, 8 do sb[#sb + 1] = 0; sb[#sb + 1] = y; sb[#sb + 1] = 0; sb[#sb + 1] = 0; sb[#sb + 1] = 3.5; sb[#sb + 1] = 3.5 end
for y = 80, 0, -8 do sb[#sb + 1] = 8; sb[#sb + 1] = y; sb[#sb + 1] = 0; sb[#sb + 1] = 0; sb[#sb + 1] = 3.5; sb[#sb + 1] = 3.5 end
car = { x = 4.2, y = 40, heading = 0, v = 15, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
driver.setPath(sb)
driver.updateGFX(0.02)
check(lastCmd.steering < 0, string.format('switchback steers left toward forward leg, not U-turn (steer=%.2f)', lastCmd.steering))

-- 5. Stale path expiry: after PATH_TTL_S (8 s), brakes smoothly (no high-speed handbrake), then holds pbrake once stopped.
driver.setPath(straight)
car = { x = 0, y = 10, heading = 0, v = 15, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
for _ = 1, 410 do driver.updateGFX(0.02) end -- 8.2 s without setPath/heartbeat
check(lastCmd.throttle == 0 and lastCmd.brake > 0 and lastCmd.parkingbrake == 0, 'expires stale path and brakes without high-speed handbrake')
car.v = 0.5
driver.updateGFX(0.02)
check(lastCmd.parkingbrake == 1, 'applies parking brake once nearly stopped')

-- 6. Skill throttle cap: Easy (0.70) limits actual pedal throttle below 0.85, Pro (1.00) allows 1.0.
driver.setParams({ aggression = 0.70, speedCap = 60 })
driver.setPath(wideStraight)
car = { x = 0, y = 10, heading = 0, v = 5, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
driver.updateGFX(0.02)
check(lastCmd.throttle > 0.75 and lastCmd.throttle < 0.85, string.format('Easy (0.70) caps throttle near 0.81 (got %.2f)', lastCmd.throttle))
driver.setParams({ aggression = 1.00, speedCap = 60 })
driver.updateGFX(0.02)
check(lastCmd.throttle >= 0.99, string.format('Pro (1.00) allows full throttle (got %.2f)', lastCmd.throttle))

-- 7. Steep 12% downhill into a tight R=25 hairpin:
--    Without 3D slope awareness (flat z=0), the car overshoots; with 3D z slope-aware braking, it stays < 2.0 m.
local function makeHairpinPath(R, straightIn, straightOut, step, grade)
  local flat = {}
  local pts = {}
  local s = 0
  local function pushPt(x, y, k)
    if #pts > 0 then
      local p = pts[#pts]
      s = s + math.sqrt((x - p[1]) ^ 2 + (y - p[2]) ^ 2)
    end
    local z = (grade or 0) * s
    pts[#pts + 1] = { x, y, k, z }
  end
  for y = 0, straightIn, step do pushPt(0, y, 0) end
  local arcLen = R * math.pi
  local nArc = math.max(8, math.floor(arcLen / step + 0.5))
  for i = 1, nArc do
    local a = i * math.pi / nArc
    pushPt(R - R * math.cos(a), straightIn + R * math.sin(a), 1 / R)
  end
  for d = step, straightOut, step do pushPt(2 * R, straightIn - d, 0) end
  for _, p in ipairs(pts) do
    flat[#flat + 1] = p[1]; flat[#flat + 1] = p[2]; flat[#flat + 1] = p[4]
    flat[#flat + 1] = p[3]; flat[#flat + 1] = 3.5; flat[#flat + 1] = 3.5
  end
  return flat, pts
end

local function runDownhillHairpin(pathGrade, carPitchSin)
  local flatHP, ptsHP = makeHairpinPath(25, 220, 100, 6, pathGrade)
  driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
  car = { x = 0, y = 0, heading = 0, v = 35, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56, sinTheta = carPitchSin }
  driver.setPath(flatHP)
  local maxErr = 0
  local firstBrakeY = nil
  for step = 1, 1200 do
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    if not firstBrakeY and lastCmd.brake > 0.1 then firstBrakeY = car.y end
    stepCar(0.02, -0.12, 0.74) -- real 12% downhill gravity & realistic whole-car grip (~0.74 g vs BASE_GRIP=0.70)
    local d = distToPolyline(car.x, car.y, ptsHP)
    if d > maxErr then maxErr = d end
    if car.x > 40 and car.y < 180 then break end
  end
  return maxErr, firstBrakeY or 999
end

local errFlat, brakeYFlat = runDownhillHairpin(0.0, 0.0)
local err3D, brakeY3D = runDownhillHairpin(-0.12, -0.12)
check(errFlat > 2.0, string.format('12%% downhill R25 hairpin WITHOUT slope awareness overshoots > 2.0 m (got %.2f m)', errFlat))
check(err3D < 2.0, string.format('12%% downhill R25 hairpin WITH 3D slope-aware braking stays < 2.0 m (got %.2f m)', err3D))
check(brakeY3D < brakeYFlat - 5.0, string.format('3D slope-aware braking starts earlier (3D y=%.1f m vs flat y=%.1f m)', brakeY3D, brakeYFlat))

-- 8. Noisy-Z guard: a single 3 m DEM spike on a flat straight must NOT trigger false emergency braking.
local noisyStraight = {}
for y = 0, 200, 8 do
  local z = (y == 80) and 3.0 or 0.0
  noisyStraight[#noisyStraight + 1] = 0; noisyStraight[#noisyStraight + 1] = y; noisyStraight[#noisyStraight + 1] = z
  noisyStraight[#noisyStraight + 1] = 0; noisyStraight[#noisyStraight + 1] = 3.5; noisyStraight[#noisyStraight + 1] = 3.5
end
driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
car = { x = 0, y = 0, heading = 0, v = 35, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56, sinTheta = 0 }
driver.setPath(noisyStraight)
local spikeMaxBrake = 0
local spikeMinV = car.v
for step = 1, 200 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  if lastCmd.brake > spikeMaxBrake then spikeMaxBrake = lastCmd.brake end
  stepCar(0.02)
  if car.v < spikeMinV then spikeMinV = car.v end
  if car.y > 160 then break end
end
check(spikeMaxBrake < 0.01 and spikeMinV >= 34.5,
  string.format('single 3 m DEM spike on flat straight triggers no false braking (maxBrake=%.3f, minV=%.2f)', spikeMaxBrake, spikeMinV))

-- 9. Static Stability Factor (SSF) rollover cap: tall SUV (T=1.6 m, hCG=1.25 m -> SSF=0.64 g) on sticky mu=1.5 tires
--    must slow down well below tire-only speed on an R60 corner so it never rolls over.
local origWheels = _G.wheels.wheels
local origGetNode = _G.obj.getNodePosition
_G.wheels.wheels = {
  [0] = { node1 = 1, node2 = 2, radius = 0.35 }, -- FL
  [1] = { node1 = 3, node2 = 4, radius = 0.35 }, -- FR
  [2] = { node1 = 5, node2 = 6, radius = 0.35 }, -- RL
  [3] = { node1 = 7, node2 = 8, radius = 0.35 }, -- RR
}
local suvNodes = {
  [1] = makeVec3(-0.8,  1.3, 0.35), [2] = makeVec3(-0.8,  1.3, 0.35),
  [3] = makeVec3( 0.8,  1.3, 0.35), [4] = makeVec3( 0.8,  1.3, 0.35),
  [5] = makeVec3(-0.8, -1.3, 0.35), [6] = makeVec3(-0.8, -1.3, 0.35),
  [7] = makeVec3( 0.8, -1.3, 0.35), [8] = makeVec3( 0.8, -1.3, 0.35),
}
_G.obj.getNodePosition = function(_, idx) return suvNodes[idx] end
_G.obj.calcCenterOfGravityRel = function() return makeVec3(0, 0.1, 1.25) end -- hCG = 1.25 m
driver.setActive(false)
driver.setActive(true)
driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
car = { x = 0, y = 0, heading = 0, v = 26, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56, sinTheta = 0 }
driver.setPath(flat60)
local suvCornerV = 99
for step = 1, 500 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  stepCar(0.02)
  if car.y > 125 and car.v < suvCornerV then suvCornerV = car.v end
  if car.x > 80 then break end
end
-- Without SSF, tire-only corner speed is sqrt(1.5*9.81*0.70*60) = 24.9 m/s; SSF=0.64g*0.80 -> ~17.4 m/s.
check(suvCornerV < 19.5, string.format('tall SUV SSF rollover cap slows R60 corner below 19.5 m/s (got %.2f m/s)', suvCornerV))

-- 10. Online MAX_STEER_RAD calibration: a tight-lock race rack (0.35 rad) adapts from 0.56 -> ~0.35 rad,
--     commanding a higher normalized steering input for the same curve.
_G.obj.calcCenterOfGravityRel = function() return makeVec3(0, 0, 0.45) end -- low sports car (SSF=1.78 g)
_G.input.steering = 0.50
_G.obj.nodeVecPlanarCosRightForward = function() return math.cos(0.175) end -- 0.175 rad at u=0.50 -> 0.35 rad lock
driver.setActive(false)
driver.setActive(true)
local flat35 = makeArcPath(35, 20, 40, 5)
car = { x = 0, y = 25, heading = 0, v = 12, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.35, sinTheta = 0 }
driver.setPath(flat35)
driver.updateGFX(0.02)
local steerBefore = lastCmd.steering
for _ = 1, 40 do driver.updateGFX(0.02) end -- let EMA converge toward 0.35 rad
local steerAfter = lastCmd.steering
check(steerAfter > steerBefore * 1.25,
  string.format('tight 0.35 rad race rack adapts maxSteerRad and increases steerCmd (%.3f -> %.3f)', steerBefore, steerAfter))

-- 11. Online aero downforce (calcTotalAeroForces): high-downforce car learns C_L/m and carries faster R120 sweeper speed.
_G.v = { data = { nodes = { { nodeWeight = 1000 } } } }
_G.obj.nodeVecPlanarCosRightForward = nil
_G.obj.calcTotalAeroForces = function() return makeVec3(0, 0, -2.0 * car.v * car.v) end -- C_L/m = 0.002 (1800 N at 30 m/s)
local flat120 = makeArcPath(120, 80, 120, 8)
-- Baseline without aero
driver.setActive(false)
driver.setActive(true)
car = { x = 0, y = 0, heading = 0, v = 35, yawRate = 0, mu = 1.2, L = 2.6, maxSteer = 0.56, sinTheta = 0 }
_G.obj.calcTotalAeroForces = function() return makeVec3(0, 0, 0) end
driver.setPath(flat120)
local noAeroMinV = 99
for step = 1, 450 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  stepCar(0.02)
  if car.y > 90 and car.v < noAeroMinV then noAeroMinV = car.v end
  if car.x > 80 then break end
end
-- Now with aero downforce learned on the straight then applied on replan
driver.setActive(false)
driver.setActive(true)
car = { x = 0, y = 0, heading = 0, v = 35, yawRate = 0, mu = 1.2, L = 2.6, maxSteer = 0.56, sinTheta = 0 }
_G.obj.calcTotalAeroForces = function() return makeVec3(0, 0, -2.0 * car.v * car.v) end
driver.setPath(flat120)
for _ = 1, 50 do driver.updateGFX(0.02) end -- learn C_L/m at 35 m/s
driver.setPath(flat120) -- replan uses learned aeroDownCoef
local aeroMinV = 99
for step = 1, 450 do
  if step % 20 == 0 then driver.heartbeat() end
  driver.updateGFX(0.02)
  stepCar(0.02)
  if car.y > 90 and car.v < aeroMinV then aeroMinV = car.v end
  if car.x > 80 then break end
end
check(aeroMinV > noAeroMinV + 2.0,
  string.format('aero downforce raises R120 sweeper speed (noAero=%.2f -> aero=%.2f m/s)', noAeroMinV, aeroMinV))

-- Restore mocks
_G.wheels.wheels = origWheels
_G.obj.getNodePosition = origGetNode
_G.obj.calcCenterOfGravityRel = nil
_G.obj.calcTotalAeroForces = nil
_G.v = nil

-- 12. Kinematic Ackermann non-double-counting: on an R=10 m circle (L=2.6 m) with front axle on path
--     and nose pointing outside tangent by arcsin(L/R) = 15.07 deg, commanded steer must match ~15.1 deg (not ~29.6 deg).
do
  local R, L = 10.0, 2.6
  local flatC = {}
  local nPts = 720
  for i = 0, nPts do
    local a = 2 * math.pi * i / nPts
    -- CW circle centered at (R, 0), starting at (0, 0) heading +y (heading = 0)
    flatC[#flatC + 1] = R * (1 - math.cos(a))
    flatC[#flatC + 1] = R * math.sin(a)
    flatC[#flatC + 1] = 0
    flatC[#flatC + 1] = 1 / R
    flatC[#flatC + 1] = 3.5
    flatC[#flatC + 1] = 3.5
  end
  local psiKin = math.asin(L / R) -- 15.07 deg; nose points LEFT (-heading) of +y tangent
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
  car = {
    x = -math.sin(-psiKin) * (L * 0.5),
    y = -math.cos(-psiKin) * (L * 0.5),
    heading = -psiKin,
    v = 0.2,
    yawRate = 0.2 / R,
    mu = 1.4,
    L = L,
    maxSteer = 0.56,
  }
  driver.setPath(flatC)
  driver.updateGFX(1.0)
  local cmdDeg = math.deg(lastCmd.steering * 0.56)
  check(math.abs(cmdDeg - math.deg(psiKin)) < 1.0,
    string.format('R10 kinematic hairpin commands ~15.1 deg without double-counting Ackermann (got %.2f deg)', cmdDeg))
end

-- 13. Closed-loop dynamic bicycle steady-state tracking (m=1400 kg, lf=lr=1.3 m) across tarmac hairpin,
--     tarmac fast sweeper, and gravel corner: steady-state |eY| stays < 0.15 m (inside 0.25 m raceline margin).
do
  local origGetVel = _G.obj.getVelocity
  local dynVel = makeVec3(0, 0, 0)
  _G.obj.getVelocity = function() return dynVel end

  local function runDynamicCircle(vTgt, R, Cf, Cr, muPatch)
    local m, lf, lr, Iz, dt = 1400.0, 1.3, 1.3, 2400.0, 0.005
    local nPts = math.max(360, math.floor(2 * math.pi * R / 0.5 + 0.5))
    local nLaps = math.max(5, math.ceil(vTgt * 10.0 / (2 * math.pi * R)) + 2)
    local flatC = {}
    for i = 0, nPts * nLaps do
      local a = 2 * math.pi * i / nPts
      flatC[#flatC + 1] = R * (1 - math.cos(a))
      flatC[#flatC + 1] = R * math.sin(a)
      flatC[#flatC + 1] = 0
      flatC[#flatC + 1] = 1 / R
      flatC[#flatC + 1] = 3.5
      flatC[#flatC + 1] = 3.5
    end
    car = { x = 0, y = 0, heading = 0, v = vTgt, yawRate = vTgt / R, mu = muPatch, L = lf + lr, maxSteer = 0.56 }
    driver.setActive(false)
    driver.setActive(true)
    driver.setParams({ aggression = 1.0, speedCap = 80, avoidCars = false })
    driver.setPath(flatC)

    local vr, rr = 0.0, vTgt / R
    local sumEy, cnt = 0.0, 0
    for step = 1, 1600 do
      local fx, fy = math.sin(car.heading), math.cos(car.heading)
      local rx, ry = fy, -fx
      dynVel = makeVec3(vTgt * fx + vr * rx, vTgt * fy + vr * ry, 0)
      car.yawRate = rr
      if step % 40 == 0 then driver.heartbeat() end
      driver.updateGFX(dt)
      local delta = lastCmd.steering * car.maxSteer
      local af = delta - math.atan2(vr + lf * rr, vTgt)
      local ar = -math.atan2(vr - lr * rr, vTgt)
      local Fyf, Fyr = Cf * af, Cr * ar
      vr = vr + ((Fyf * math.cos(delta) + Fyr) / m - vTgt * rr) * dt
      rr = rr + ((lf * Fyf * math.cos(delta) - lr * Fyr) / Iz) * dt
      car.heading = car.heading + rr * dt
      local fx2, fy2 = math.sin(car.heading), math.cos(car.heading)
      local rx2, ry2 = fy2, -fx2
      car.x = car.x + (vTgt * fx2 + vr * rx2) * dt
      car.y = car.y + (vTgt * fy2 + vr * ry2) * dt
      if step >= 1200 then
        local xf, yf = car.x + lf * fx2, car.y + lf * fy2
        local rad = math.sqrt((xf - R) ^ 2 + yf ^ 2)
        sumEy = sumEy + (rad - R)
        cnt = cnt + 1
      end
    end
    return sumEy / cnt
  end

  local eyHairpin = runDynamicCircle(10.0, 11.1, 85000.0, 105000.0, 1.40)
  local eySweeper = runDynamicCircle(35.0, 125.0, 85000.0, 105000.0, 1.40)
  local eyGravel  = runDynamicCircle(22.0, 75.0,  35000.0, 30000.0,  0.60)
  check(math.abs(eyHairpin) < 0.15, string.format('dynamic tarmac hairpin steady |eY| < 0.15 m (got %+.3f m)', eyHairpin))
  check(math.abs(eySweeper) < 0.15, string.format('dynamic tarmac sweeper steady |eY| < 0.15 m (got %+.3f m)', eySweeper))
  check(math.abs(eyGravel) < 0.15,  string.format('dynamic gravel corner steady |eY| < 0.15 m (got %+.3f m)', eyGravel))

  -- 14. High-passed K_BETA: steady body slip produces zero static countersteer, while a sudden oversteer
  --     slip spike triggers countersteer (negative steer delta on a right-hand oversteer slide).
  driver.setActive(false)
  driver.setActive(true)
  driver.setPath(wideStraight)
  car = { x = 0, y = 20, heading = 0, v = 25, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  -- Settle steady -6 deg body slip (vLat < 0) for 4 seconds
  dynVel = makeVec3(-25 * math.tan(math.rad(6.0)), 25, 0)
  for _ = 1, 200 do driver.updateGFX(0.02) end
  local steerSteady = lastCmd.steering
  -- Sudden snap-oversteer spike to -14 deg (additional -8 deg transient)
  dynVel = makeVec3(-25 * math.tan(math.rad(14.0)), 25, 0)
  driver.updateGFX(0.02)
  local steerSpike = lastCmd.steering
  check(math.abs(steerSteady) < 0.01, string.format('steady body slip has zero static K_BETA bias (got %.4f)', steerSteady))
  check(steerSpike < steerSteady - 0.03, string.format('sudden oversteer slip spike triggers countersteer (%.4f -> %.4f)', steerSteady, steerSpike))

  -- 15. Local yaw-rate feedback (no premature Term-5 turn-in kick before curve start):
  --     On a straight 0.15 s before an R=25 m curve at 15 m/s (kHere=0, kRef=0.04, yawRight=0),
  --     commanded steer should equal alphaFrontFF (~4.2 deg), not alphaFrontFF + K_YAW*v*kRef (~9.0 deg).
  local straightToCurve = {}
  for y = 0, 130, 1 do
    local k = y >= 100 and (1 / 25.0) or 0.0
    straightToCurve[#straightToCurve + 1] = 0
    straightToCurve[#straightToCurve + 1] = y
    straightToCurve[#straightToCurve + 1] = 0
    straightToCurve[#straightToCurve + 1] = k
    straightToCurve[#straightToCurve + 1] = 3.5
    straightToCurve[#straightToCurve + 1] = 3.5
  end
  driver.setActive(false)
  driver.setActive(true)
  car = { x = 0, y = 96.5, heading = 0, v = 15, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  dynVel = makeVec3(0, 15, 0)
  driver.setPath(straightToCurve)
  driver.updateGFX(1.0)
  local preEntryDeg = math.deg(lastCmd.steering * 0.56)
  check(preEntryDeg > 3.0 and preEntryDeg < 5.5,
    string.format('pre-entry straight applies smooth alphaFrontFF (~4.2 deg) without Term-5 kick (got %.2f deg)', preEntryDeg))

  -- 16. Midpoint friction-circle speed profile (D1): a sharp hairpin apex does NOT freeze flanking stations
  --     at apex minimum speed; car accelerates immediately past the apex (higher throttle/speed at apex + 5 m).
  local sharpHP = {}
  for s = 0, 200, 5 do
    local k = 0.08 * math.exp(-0.5 * ((s - 100) / 6.0) ^ 2)
    sharpHP[#sharpHP + 1] = 0
    sharpHP[#sharpHP + 1] = s
    sharpHP[#sharpHP + 1] = 0
    sharpHP[#sharpHP + 1] = k
    sharpHP[#sharpHP + 1] = 3.5
    sharpHP[#sharpHP + 1] = 3.5
  end
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
  local apexV = math.sqrt(1.56 * 9.81 * 0.70 / 0.08) -- ~11.57 m/s
  car = { x = 0, y = 100.0 - 1.3, heading = 0, v = apexV, yawRate = 0, mu = 1.56, L = 2.6, maxSteer = 0.56 }
  dynVel = makeVec3(0, apexV, 0)
  driver.setPath(sharpHP)
  driver.updateGFX(0.02)
  -- With midpoint gripLeft, vTarget at sAt + 4 m (>100 m) exceeds apexV so driver commands positive throttle > 0.35.
  -- With the old endpoint zero-grip plateau, vTarget was frozen at apexV (throttle ~0.15).
  check(lastCmd.throttle > 0.35,
    string.format('midpoint friction circle avoids apex zero-grip plateau and accelerates on exit (thr=%.2f)', lastCmd.throttle))

  -- 17. Live surface mu transition (D2 part 1): crossing from tarmac (mu=1.56) onto gravel (mu=0.65)
  --     without a new setPath triggers rebuildSpeeds() within 0.3 s and applies braking for upcoming corner.
  local flatR25 = makeArcPath(25, 120, 60, 5)
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
  car = { x = 0, y = 70, heading = 0, v = 26, yawRate = 0, mu = 1.56, L = 2.6, maxSteer = 0.56 }
  dynVel = makeVec3(0, 26, 0)
  driver.setPath(flatR25)
  driver.updateGFX(0.02)
  local brakeOnTarmac = lastCmd.brake
  -- Cross onto gravel (mu drops from 1.56 -> 0.65) with NO new setPath call
  car.mu = 0.65
  for _ = 1, 15 do driver.updateGFX(0.02) end -- 0.30 s >= MU_POLL_INTERVAL_S (0.25 s)
  local brakeOnGravel = lastCmd.brake
  check(brakeOnTarmac < 0.05 and brakeOnGravel > 0.35,
    string.format('live tarmac->gravel mu drop rebuilds speeds and brakes without new setPath (tarmac=%.2f -> gravel=%.2f)',
      brakeOnTarmac, brakeOnGravel))

  -- 18. Transient tarmac mu dip (e.g. 1.55 -> 1.47 during a 190 km/h replan) is filtered by muSmooth
  --     and must NOT trigger a phantom full-brake jab on a fast sweeper.
  local flatSweeper = makeArcPath(230, 80, 120, 5)
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 70, avoidCars = false })
  car = { x = 0, y = 70, heading = 0, v = 49.0, yawRate = 0, mu = 1.55, L = 2.6, maxSteer = 0.56 }
  dynVel = makeVec3(0, 49.0, 0)
  driver.setPath(flatSweeper)
  for _ = 1, 5 do driver.updateGFX(0.02) end
  -- Simulate a brief 5% contact-patch dip right as setPath replans
  car.mu = 1.47
  driver.setPath(flatSweeper)
  driver.updateGFX(0.02)
  check(lastCmd.brake < 0.05,
    string.format('transient 5%% tarmac mu dip on replan does not trigger phantom braking (brk=%.2f)', lastCmd.brake))

  -- 19. Ultra-tight Stelvio switchback guard: at full steering lock with large heading error (psiE=0.75 rad)
  --     and 7 m/s right at a sharp hairpin apex, driver must NOT floor throttle into the outside wall.
  local tightSwitchback = {}
  for s = 0, 80, 2 do
    local k = (s >= 20 and s <= 32) and 0.18 or 0.0
    tightSwitchback[#tightSwitchback + 1] = 0
    tightSwitchback[#tightSwitchback + 1] = s
    tightSwitchback[#tightSwitchback + 1] = 0
    tightSwitchback[#tightSwitchback + 1] = k
    tightSwitchback[#tightSwitchback + 1] = 3.5
    tightSwitchback[#tightSwitchback + 1] = 3.5
  end
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 60, avoidCars = false })
  -- Car heading is 0.75 rad left of path tangent (+y), moving at 7 m/s at s=30 (just 2 m before exit straight)
  car = { x = 0, y = 28.7, heading = -0.75, v = 7.0, yawRate = 0.5, mu = 1.55, L = 2.6, maxSteer = 0.56 }
  dynVel = makeVec3(math.sin(-0.75) * 7.0, math.cos(-0.75) * 7.0, 0)
  driver.setPath(tightSwitchback)
  driver.updateGFX(0.25)
  check(lastCmd.throttle == 0 and lastCmd.brake > 0.08,
    string.format('ultra-tight switchback cuts throttle and applies rotation brake at psiE=0.75 (thr=%.2f, brk=%.2f)',
      lastCmd.throttle, lastCmd.brake))

  _G.obj.getVelocity = origGetVel
end

-- 20. launchAtTargetSpeed: launches along vehicle forward direction at scaled racing-line speed
--     (fast on straight, slow in tight corner, respects optional maxSpeed cap).
do
  local appliedVel, appliedDt = nil, nil
  _G.thrusters = { applyVelocity = function(v, dt) appliedVel, appliedDt = v, dt end }
  local origGetVel = _G.obj.getVelocity
  _G.obj.getVelocity = function() return makeVec3(0, 0, 0) end

  local straight = {}
  for s = 0, 200, 5 do
    straight[#straight + 1] = 0; straight[#straight + 1] = s; straight[#straight + 1] = 0
    straight[#straight + 1] = 0; straight[#straight + 1] = 3.5; straight[#straight + 1] = 3.5
  end
  car = { x = 0, y = 0, heading = 0, v = 0, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  driver.setActive(false)
  driver.setParams({ aggression = 1.0, speedCap = 50, avoidCars = false })
  driver.setPath(straight)
  driver.setActive(true)
  local vStraight = driver.launchAtTargetSpeed(0.85)
  check(appliedVel and math.abs(vStraight - 42.5) < 0.5 and math.abs(appliedVel.y - 42.5) < 0.5,
    string.format('launchAtTargetSpeed launches straight at 85%% of raceline speed (got %.2f)', vStraight))
  check(appliedDt and appliedDt >= 0.25 and appliedDt <= 1.0,
    string.format('launchAtTargetSpeed passes timed rampDt in [0.25, 1.0] to thrusters.applyVelocity (got %.2f)', appliedDt or 0))

  appliedVel, appliedDt = nil, nil
  local vCapped = driver.launchAtTargetSpeed(0.85, 20)
  check(appliedVel and math.abs(vCapped - 17.0) < 0.5 and math.abs(appliedVel.y - 17.0) < 0.5,
    string.format('launchAtTargetSpeed respects optional maxSpeed cap (got %.2f)', vCapped))

  local tightCorner = {}
  for s = 0, 200, 5 do
    tightCorner[#tightCorner + 1] = 0; tightCorner[#tightCorner + 1] = s; tightCorner[#tightCorner + 1] = 0
    tightCorner[#tightCorner + 1] = 0.04; tightCorner[#tightCorner + 1] = 3.5; tightCorner[#tightCorner + 1] = 3.5
  end
  appliedVel, appliedDt = nil, nil
  driver.setPath(tightCorner)
  local vCorner = driver.launchAtTargetSpeed(0.85)
  check(appliedVel and vCorner > 10.0 and vCorner < 16.0 and appliedDt >= 0.25,
    string.format('launchAtTargetSpeed slows launch for tight R=25m corner (got %.2f)', vCorner))

  _G.thrusters = nil
  _G.obj.getVelocity = origGetVel
end

-- 21. Smooth high-speed highway overtake (50 m/s closing on 35 m/s rival):
--     passes cleanly with zero collision, stays inside road, and merges smoothly back without wobble.
do
  local hwy = {}
  for s = 0, 500, 5 do
    hwy[#hwy + 1] = 0; hwy[#hwy + 1] = s; hwy[#hwy + 1] = 0
    hwy[#hwy + 1] = 0; hwy[#hwy + 1] = 3.5; hwy[#hwy + 1] = 3.5
  end
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 55, avoidCars = true })
  car = { x = 0, y = 0, heading = 0, v = 50, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  driver.setPath(hwy)
  local rivalY = 65.0
  local collided, passedRival, maxAbsX, maxSteerJump = false, false, 0.0, 0.0
  local prevStr = 0.0
  for step = 1, 450 do
    rivalY = rivalY + 35.0 * 0.02
    _G.mapmgr.objects = { [2] = { pos = makeVec3(0.0, rivalY, 0), vel = makeVec3(0, 35.0, 0) } }
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    local dStr = math.abs(lastCmd.steering - prevStr)
    if dStr > maxSteerJump then maxSteerJump = dStr end
    prevStr = lastCmd.steering
    stepCar(0.02)
    if math.abs(car.x) > maxAbsX then maxAbsX = math.abs(car.x) end
    if math.abs(car.y - rivalY) < 3.5 and math.abs(car.x) < 1.9 then collided = true; break end
    if car.y > rivalY + 25.0 then passedRival = true; break end
  end
  _G.mapmgr.objects = {}
  check(not collided and passedRival, string.format('highway overtake passes 35 m/s rival cleanly (collided=%s passed=%s)', tostring(collided), tostring(passedRival)))
  check(maxAbsX < 3.2, string.format('highway overtake stays well inside 3.5 m road (max|x|=%.2f m)', maxAbsX))
  check(maxSteerJump < 0.18, string.format('quintic highway overtake has smooth steering without step spikes (max dStr=%.3f)', maxSteerJump))

  -- 22. Hysteresis side lock: once committed to a passing side (both sides open), minor rival weave does not flip sides.
  local hwyWide = {}
  for s = 0, 500, 5 do
    hwyWide[#hwyWide + 1] = 0; hwyWide[#hwyWide + 1] = s; hwyWide[#hwyWide + 1] = 0
    hwyWide[#hwyWide + 1] = 0; hwyWide[#hwyWide + 1] = 4.2; hwyWide[#hwyWide + 1] = 4.2
  end
  driver.setActive(false)
  driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = 55, avoidCars = true })
  car = { x = 0.1, y = 0, heading = 0, v = 40, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  driver.setPath(hwyWide)
  _G.mapmgr.objects = { [2] = { pos = makeVec3(-0.1, 45.0, 0), vel = makeVec3(0, 28.0, 0) } }
  for _ = 1, 10 do driver.updateGFX(0.02); stepCar(0.02) end
  local steerCommitted = lastCmd.steering
  -- Rival weaves slightly right of car (+0.3 m) within lock window while right side still has >= 2.2 m room
  _G.mapmgr.objects = { [2] = { pos = makeVec3(car.x + 0.3, car.y + 40.0, 0), vel = makeVec3(0, 28.0, 0) } }
  driver.updateGFX(0.02)
  local steerAfterWeave = lastCmd.steering
  check(steerCommitted > 0.01 and steerAfterWeave > 0.0,
    string.format('side hysteresis lock prevents flip-flop on minor rival weave (%.3f -> %.3f)', steerCommitted, steerAfterWeave))

  -- 23. Mid-overtake setPath() re-anchoring: resetting path s->0 mid-lane-change does not snap steering backward.
  local hwyShifted = {}
  for s = 0, 400, 5 do
    hwyShifted[#hwyShifted + 1] = 0; hwyShifted[#hwyShifted + 1] = car.y + s; hwyShifted[#hwyShifted + 1] = 0
    hwyShifted[#hwyShifted + 1] = 0; hwyShifted[#hwyShifted + 1] = 4.2; hwyShifted[#hwyShifted + 1] = 4.2
  end
  local steerBeforeReplan = lastCmd.steering
  driver.setPath(hwyShifted)
  driver.updateGFX(0.02)
  local steerAfterReplan = lastCmd.steering
  check(math.abs(steerAfterReplan - steerBeforeReplan) < 0.08,
    string.format('mid-overtake setPath re-anchors quintic smoothly (%.3f -> %.3f)', steerBeforeReplan, steerAfterReplan))
  _G.mapmgr.objects = {}
end

driver.setActive(false)
print(string.format('earth rally driver: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
