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
  getDirectionVector = function() return makeVec3(math.sin(car.heading), math.cos(car.heading), 0) end,
  getDirectionVectorUp = function() return makeVec3(0, 0, 1) end,
  getVelocity = function() return makeVec3(math.sin(car.heading) * car.v, math.cos(car.heading) * car.v, 0) end,
  getYawAngularVelocity = function() return car.yawRate end, -- positive = right/CW
  getStaticFrictionCoef = function() return car.mu end,
  getNodePosition = function(idx)
    local d = idx == 1 and (car.L * 0.5) or (-car.L * 0.5)
    return makeVec3(math.sin(car.heading) * d, math.cos(car.heading) * d, 0)
  end,
}

local driver = require('earthRallyDriver')

local function stepCar(dt)
  local g = 9.81
  local maxAccel = car.mu * g
  local delta = lastCmd.steering * car.maxSteer
  local aLong = lastCmd.throttle * 6.0 - lastCmd.brake * maxAccel * 0.95 - lastCmd.parkingbrake * 4.0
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

-- 1. R60 90-deg corner stays well inside 3.5 m road half-width and restores gearbox on deactivate.
driver.onExtensionLoaded()
driver.setParams({ aggression = 1.0, frictionMult = 1.0, speedCap = 60, avoidCars = true })
local flat60, pts60 = makeArcPath(60, 120, 120, 8)
car = { x = 0, y = 0, heading = 0, v = 30, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
driver.setActive(true)
check(_G.electrics.values.gearboxMode == 'arcade', 'switches gearbox to arcade')
driver.setPath(flat60)
local maxErr = 0
for _ = 1, 800 do
  driver.updateGFX(0.02)
  stepCar(0.02)
  local best = math.huge
  for _, p in ipairs(pts60) do
    local d = math.sqrt((car.x - p[1]) ^ 2 + (car.y - p[2]) ^ 2)
    if d < best then best = d end
  end
  if best > maxErr then maxErr = best end
  if car.x > 140 then break end
end
check(maxErr < 3.5, string.format('R60 corner stays within 3.5 m road (got %.2f m)', maxErr))
driver.setActive(false)
check(_G.electrics.values.gearboxMode == 'realistic', 'restores realistic gearbox on deactivate')

-- 2. Low grip (mu = 0.15) genuinely slows down instead of treating mu < 0.2 as 1.0.
car = { x = 0, y = 0, heading = 0, v = 20, yawRate = 0, mu = 0.15, L = 2.6, maxSteer = 0.56 }
driver.setActive(true)
driver.setPath(flat60)
local lowErr = 0
for _ = 1, 900 do
  driver.updateGFX(0.02)
  stepCar(0.02)
  local best = math.huge
  for _, p in ipairs(pts60) do
    local d = math.sqrt((car.x - p[1]) ^ 2 + (car.y - p[2]) ^ 2)
    if d < best then best = d end
  end
  if best > lowErr then lowErr = best end
  if car.y > 140 and car.x > 40 then break end
end
check(lowErr < 6.0, string.format('low-grip mu=0.15 stays controlled (got %.2f m)', lowErr))

-- 3. Stationary car on straight: brakes to a full stop before collision.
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
check(car.y < 88.0 and car.v < 0.5, string.format('stops before parked car (y=%.1f, v=%.2f)', car.y, car.v))
_G.mapmgr.objects = {}

-- 4. Switchback: opposite return leg 8 m away does not cause a U-turn.
local sb = {}
for y = 0, 80, 8 do sb[#sb + 1] = 0; sb[#sb + 1] = y; sb[#sb + 1] = 0; sb[#sb + 1] = 0; sb[#sb + 1] = 3.5; sb[#sb + 1] = 3.5 end
for y = 80, 0, -8 do sb[#sb + 1] = 8; sb[#sb + 1] = y; sb[#sb + 1] = 0; sb[#sb + 1] = 0; sb[#sb + 1] = 3.5; sb[#sb + 1] = 3.5 end
car = { x = 4.2, y = 40, heading = 0, v = 15, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
driver.setPath(sb)
driver.updateGFX(0.02)
check(lastCmd.steering < 0, string.format('switchback steers left toward forward leg, not U-turn (steer=%.2f)', lastCmd.steering))

-- 5. Stale path expiry: after PATH_TTL_S (6 s), applies brake + parking brake.
driver.setPath(straight)
car = { x = 0, y = 10, heading = 0, v = 15, yawRate = 0, mu = 1.0, L = 2.6, maxSteer = 0.56 }
for _ = 1, 310 do driver.updateGFX(0.02) end -- 6.2 s without setPath
check(lastCmd.throttle == 0 and lastCmd.brake > 0 and lastCmd.parkingbrake == 1, 'expires stale path and stops')

driver.setActive(false)
print(string.format('earth rally driver: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
