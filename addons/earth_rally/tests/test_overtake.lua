-- Dedicated traffic & multi-vehicle overtaking tests for earthRallyDriver/overtake.lua
-- and earthRallyDriver/overtakeScan.lua.
-- Run: python addons/earth_rally/tests/run_lua_tests.py addons/earth_rally/tests/test_overtake.lua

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
  function v:length() return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z) end
  return v
end
_G.vec3, _G.FILTER_DIRECT = makeVec3, 1
local car = { x = 0, y = 0, z = 0, heading = 0, v = 0, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
local lastCmd = { steering = 0, throttle = 0, brake = 0, parkingbrake = 0 }
local mockObjects = {}
_G.input = { event = function(t, val) lastCmd[t] = val end }
_G.electrics = { values = { gearboxMode = 'realistic' } }
_G.controller = { mainController = { setGearboxMode = function(m) _G.electrics.values.gearboxMode = m end } }
_G.ai = { mode = 'disabled', setMode = function(m) _G.ai.mode = m end }
_G.wheels = { wheels = { [0] = { node1 = 1 }, [1] = { node1 = 2 } } }
_G.mapmgr = { objects = mockObjects, getObjects = function() return mockObjects end }
_G.obj = {
  getId = function() return 1 end,
  getInitialWidth = function() return 1.90 end,
  getInitialLength = function() return 4.60 end,
  getPosition = function() return makeVec3(car.x, car.y, car.z) end,
  getFrontPosition = function()
    return makeVec3(car.x + math.sin(car.heading) * (car.L * 0.5), car.y + math.cos(car.heading) * (car.L * 0.5), car.z)
  end,
  getDirectionVector = function() return makeVec3(math.sin(car.heading), math.cos(car.heading), 0) end,
  getDirectionVectorUp = function() return makeVec3(0, 0, 1) end,
  getVelocity = function() return makeVec3(math.sin(car.heading) * car.v, math.cos(car.heading) * car.v, 0) end,
  getYawAngularVelocity = function() return car.yawRate end,
  getStaticFrictionCoef = function() return car.mu end,
  getNodePosition = function(_, idx)
    local d = idx == 1 and (car.L * 0.5) or (-car.L * 0.5)
    return makeVec3(math.sin(car.heading) * d, math.cos(car.heading) * d, 0)
  end,
  getObjectCenterPositionXYZ = function(_, oid) local o = mockObjects[oid]; return o.pos.x, o.pos.y, o.pos.z end,
  getObjectDirectionVectorXYZ = function(_, oid) local d = mockObjects[oid].dirVec or makeVec3(0, 1, 0); return d.x, d.y, d.z end,
  getObjectInitialWidth = function(_, oid) return mockObjects[oid].width or 1.90 end,
  getObjectInitialLength = function(_, oid) return mockObjects[oid].length or 4.60 end,
}

local driver = require('earthRallyDriver')
local overtake = require('earthRallyDriver/overtake')
local navigation = require('earthRallyDriver/navigation')
local speedplan = require('earthRallyDriver/speedplan')

local function setObjects(tbl)
  mockObjects = tbl
  _G.mapmgr.objects = tbl
end

local function stepCar(dt)
  local maxAccel = car.mu * 9.81
  local delta = lastCmd.steering * car.maxSteer
  local aLong = lastCmd.throttle * 6.5 - lastCmd.brake * maxAccel * 0.95 - lastCmd.parkingbrake * 4.0
  car.v = math.max(0, car.v + aLong * dt)
  local maxYaw = car.v > 0.5 and (maxAccel / car.v) or 2.0
  local wantYaw = math.max(-maxYaw, math.min(maxYaw, (car.v / car.L) * math.tan(delta)))
  car.yawRate = car.yawRate + math.min(1.0, dt / 0.06) * (wantYaw - car.yawRate)
  car.heading = car.heading + car.yawRate * dt
  car.x, car.y = car.x + math.sin(car.heading) * car.v * dt, car.y + math.cos(car.heading) * car.v * dt
end
local function makeStraight(len, rL, rR, xOff)
  local flat, xo = {}, xOff or 0.0
  for y = 0, len, 5 do
    flat[#flat+1], flat[#flat+2], flat[#flat+3], flat[#flat+4], flat[#flat+5], flat[#flat+6] = xo, y, 0, 0, rL, rR
  end
  return flat
end
local function resetDriver(pathFlat, speedCap)
  setObjects({})
  driver.setActive(false); driver.setActive(true)
  driver.setParams({ aggression = 1.0, speedCap = speedCap or 45, avoidCars = true })
  driver.setPath(pathFlat)
end

-- 1. Solo AI parity: with no other vehicles, overtake.update returns exact 0, 0, 0, 0, nil.
do
  setObjects({})
  local st = {
    curIdx = 1, currentABrk = 8.0, currentALat = 9.5,
    params = { avoidCars = true },
    path = {
      { x = 0, y = 0, z = 0, k = 0, rL = 3.5, rR = 3.5, s = 0, v = 40 },
      { x = 0, y = 100, z = 0, k = 0, rL = 3.5, rR = 3.5, s = 100, v = 40 },
    },
    overtake = overtake.newState(),
  }
  local cfg = { AVOID_DIST_MAX = 120.0, AVOID_LAT_MAX = 2.6, AVOID_STOP_GAP = 7.5 }
  local d, dp, dpp, dppL, cap = overtake.update(st, cfg, navigation, speedplan, 0.02, 10, 0, 30, 3.5, 3.5, 5.4, 0, 0)
  check(d == 0.0 and dp == 0.0 and dpp == 0.0 and dppL == 0.0 and cap == nil,
    string.format('solo AI returns exact 0,0,0,0,nil (got %.3f,%.3f,%.3f,%.3f,%s)', d, dp, dpp, dppL, tostring(cap)))
end

-- 2. AI traffic visibility (`active = false` in mapmgr): detects and passes cleanly.
do
  local road = makeStraight(500, 3.5, 3.5)
  car = { x = 1.75, y = 0, z = 0, heading = 0, v = 35, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 40)
  local trafY = 55.0
  local collided, passedCar = false, false
  for step = 1, 400 do
    trafY = trafY + 18.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(1.75, trafY, 0), vel = makeVec3(0, 18.0, 0), dirVec = makeVec3(0, 1, 0) },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.y - trafY) < 4.2 and math.abs(car.x - 1.75) < 1.85 then collided = true; break end
    if car.y > trafY + 18.0 then passedCar = true; break end
  end
  check(not collided and passedCar,
    string.format('passes active=false AI traffic car cleanly (collided=%s passed=%s x=%.2f y=%.1f)', tostring(collided), tostring(passedCar), car.x, car.y))
end

-- 3. Oncoming traffic wait-then-pass on a 2-way road (7 m wide).
do
  local road = makeStraight(700, 3.5, 3.5)
  car = { x = 1.75, y = 0, z = 0, heading = 0, v = 32, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 38)
  local slowY = 55.0
  local incY = 140.0
  local hitSlow, hitInc, passedSlow, waitedForInc = false, false, false, false
  for step = 1, 700 do
    slowY = slowY + 16.0 * 0.02
    incY = incY - 22.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(1.75, slowY, 0), vel = makeVec3(0, 16.0, 0), dirVec = makeVec3(0, 1, 0) },
      [3] = { active = false, pos = makeVec3(-1.75, incY, 0), vel = makeVec3(0, -22.0, 0), dirVec = makeVec3(0, -1, 0) },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    stepCar(0.02)
    if incY > car.y and car.x > -0.2 then waitedForInc = true end
    if math.abs(car.y - slowY) < 4.2 and math.abs(car.x - 1.75) < 1.85 then hitSlow = true; break end
    if math.abs(car.y - incY) < 4.2 and math.abs(car.x - (-1.75)) < 1.85 then hitInc = true; break end
    if car.y > slowY + 15.0 then passedSlow = true; break end
  end
  check(not hitSlow and not hitInc and waitedForInc and passedSlow,
    string.format('waits for oncoming car then overtakes cleanly (hitSlow=%s hitInc=%s waited=%s passed=%s)',
      tostring(hitSlow), tostring(hitInc), tostring(waitedForInc), tostring(passedSlow)))
end

-- 4. Switchback return leg outside road corridor is rejected (no false braking/swerve).
do
  local road = makeStraight(300, 3.5, 3.5)
  car = { x = 0, y = 20, z = 0, heading = 0, v = 35, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 45)
  setObjects({
    [2] = { active = false, pos = makeVec3(8.5, 65, 0), vel = makeVec3(0, -20.0, 0), dirVec = makeVec3(0, -1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.brake < 0.01 and math.abs(lastCmd.steering) < 0.02,
    string.format('off-corridor switchback return leg ignored (brk=%.3f str=%.3f)', lastCmd.brake, lastCmd.steering))
end

-- 5. Staggered 2-car traffic block (right lane + left lane) -> trails safely without swerving into Car B.
do
  local road = makeStraight(500, 3.5, 3.5)
  car = { x = 1.6, y = 0, z = 0, heading = 0, v = 30, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 40)
  local yA, yB = 55.0, 68.0
  local hitA, hitB = false, false
  for step = 1, 250 do
    yA = yA + 16.0 * 0.02
    yB = yB + 16.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(1.6, yA, 0), vel = makeVec3(0, 16.0, 0), dirVec = makeVec3(0, 1, 0) },
      [3] = { active = false, pos = makeVec3(-1.6, yB, 0), vel = makeVec3(0, 16.0, 0), dirVec = makeVec3(0, 1, 0) },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.y - yA) < 4.2 and math.abs(car.x - 1.6) < 1.85 then hitA = true; break end
    if math.abs(car.y - yB) < 4.2 and math.abs(car.x - (-1.6)) < 1.85 then hitB = true; break end
  end
  check(not hitA and not hitB and car.y < yA,
    string.format('staggered 2-car block trails safely without collision (hitA=%s hitB=%s y=%.1f yA=%.1f)',
      tostring(hitA), tostring(hitB), car.y, yA))
end

-- 6. Side-by-side + second car dead ahead in passing lane -> brakes for second car (not shadowed).
do
  local road = makeStraight(300, 3.5, 3.5)
  car = { x = -1.5, y = 50, z = 0, heading = 0, v = 32, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 45)
  setObjects({
    [2] = { active = false, pos = makeVec3(1.6, 51.0, 0), vel = makeVec3(0, 25.0, 0), dirVec = makeVec3(0, 1, 0) },
    [3] = { active = false, pos = makeVec3(-1.5, 72.0, 0), vel = makeVec3(0, 8.0, 0), dirVec = makeVec3(0, 1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.brake > 0.25,
    string.format('side-by-side with slow car dead ahead applies braking (brk=%.3f)', lastCmd.brake))
end

-- 7. Mid-overtake pinned setPath() replan does NOT swerve an extra offset off the road.
do
  local road = makeStraight(400, 3.5, 3.5, 0.0)
  car = { x = 0.0, y = 0, z = 0, heading = 0, v = 30, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 40)
  local trafY = 65.0
  for step = 1, 45 do
    trafY = trafY + 15.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(0.5, trafY, 0), vel = makeVec3(0, 15.0, 0), dirVec = makeVec3(0, 1, 0) },
    })
    driver.updateGFX(0.02)
    stepCar(0.02)
  end
  local xBefore = car.x
  local strBefore = lastCmd.steering
  -- Simulate GE rival/steering.lua pinning the new path start to (car.x, car.y) with updated rL/rR.
  local pinned = {}
  local newRL = 3.5 + car.x
  local newRR = 3.5 - car.x
  for ds = 0, 300, 5 do
    pinned[#pinned + 1] = car.x; pinned[#pinned + 1] = car.y + ds; pinned[#pinned + 1] = 0
    pinned[#pinned + 1] = 0; pinned[#pinned + 1] = newRL; pinned[#pinned + 1] = newRR
  end
  driver.setPath(pinned)
  local maxAbsX = math.abs(car.x)
  for step = 1, 30 do
    trafY = trafY + 15.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(0.5, trafY, 0), vel = makeVec3(0, 15.0, 0), dirVec = makeVec3(0, 1, 0) },
    })
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.x) > maxAbsX then maxAbsX = math.abs(car.x) end
  end
  check(xBefore < -0.5 and maxAbsX < 3.2,
    string.format('mid-overtake pinned replan stays inside road without swerve (xBefore=%.2f max|x|=%.2f strBefore=%.3f)',
      xBefore, maxAbsX, strBefore))
end

-- 8. Overpass / bridge Z-filter: car 6 m above or below is ignored.
do
  local road = makeStraight(300, 3.5, 3.5)
  car = { x = 0, y = 20, z = 0, heading = 0, v = 35, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 45)
  setObjects({
    [2] = { active = false, pos = makeVec3(0, 45, 6.0), vel = makeVec3(0, 0, 0), dirVec = makeVec3(0, 1, 0) },
    [3] = { active = false, pos = makeVec3(0, 50, -6.0), vel = makeVec3(0, 0, 0), dirVec = makeVec3(0, 1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.brake < 0.01 and math.abs(lastCmd.steering) < 0.02,
    string.format('overpass/underpass vehicles (+/-6 m Z) ignored (brk=%.3f str=%.3f)', lastCmd.brake, lastCmd.steering))
end

-- 9. Wide 10 m truck in right lane on 8 m road: passes with real mirror clearance and doesn't cut in early.
do
  local road = makeStraight(600, 4.0, 4.0)
  car = { x = 1.75, y = 0, z = 0, heading = 0, v = 35, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 42)
  local truckY = 65.0
  local minLatClear = math.huge
  local collided, passedTruck = false, false
  for step = 1, 450 do
    truckY = truckY + 18.0 * 0.02
    setObjects({
      [2] = {
        active = false, pos = makeVec3(1.75, truckY, 0), vel = makeVec3(0, 18.0, 0),
        dirVec = makeVec3(0, 1, 0), width = 2.50, length = 10.0,
      },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.y - truckY) < 7.2 then
      local c2c = math.abs(car.x - 1.75)
      if c2c < minLatClear then minLatClear = c2c end
      if c2c < 2.20 then collided = true; break end -- 0.95 + 1.25 = 2.20 m physical contact
    end
    if car.y > truckY + 16.0 then passedTruck = true; break end
  end
  check(not collided and passedTruck and minLatClear >= 2.35,
    string.format('wide 10 m truck passed cleanly with real mirror clearance (collided=%s passed=%s minC2C=%.2f m)',
      tostring(collided), tostring(passedTruck), minLatClear))
end

-- 10. Wide 2.5 m truck centered on narrow 6 m road: refuses sideswipe and trails safely.
do
  local road = makeStraight(400, 3.0, 3.0)
  car = { x = 0, y = 0, z = 0, heading = 0, v = 30, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 40)
  local truckY = 65.0
  local collided = false
  for step = 1, 250 do
    truckY = truckY + 15.0 * 0.02
    setObjects({
      [2] = {
        active = false, pos = makeVec3(0.0, truckY, 0), vel = makeVec3(0, 15.0, 0),
        dirVec = makeVec3(0, 1, 0), width = 2.50, length = 10.0,
      },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02)
    stepCar(0.02)
    if math.abs(car.y - truckY) < 7.2 and math.abs(car.x) < 2.20 then collided = true; break end
  end
  check(not collided and car.y < truckY - 5.0,
    string.format('wide truck centered on 6 m road triggers safe trailing (collided=%s y=%.1f truckY=%.1f)',
      tostring(collided), car.y, truckY))
end

-- 11. Smooth car-following: coast deadband, proportional brake, and corner-entry brakeFF suppression while trailing.
do
  local narrowRoad = makeStraight(300, 1.5, 1.5)
  car = { x = 0, y = 10, z = 0, heading = 0, v = 18.2, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(narrowRoad, 50)
  setObjects({ [2] = { active = false, pos = makeVec3(0.0, 17.9, 0), vel = makeVec3(0, 18.0, 0), dirVec = makeVec3(0, 1, 0) } })
  driver.updateGFX(0.02)
  check(lastCmd.brake == 0 and lastCmd.throttle == 0, string.format('trailing coast deadband (thr=%.3f brk=%.3f)', lastCmd.throttle, lastCmd.brake))
  car.v = 20.0; driver.updateGFX(0.02)
  check(lastCmd.brake > 0.35 and lastCmd.brake < 0.65, string.format('trailing proportional brake (brk=%.3f)', lastCmd.brake))
  local cornerAhead = {}
  for s = 0, 200, 4 do
    cornerAhead[#cornerAhead + 1] = 0; cornerAhead[#cornerAhead + 1] = s; cornerAhead[#cornerAhead + 1] = 0
    cornerAhead[#cornerAhead + 1] = (s >= 60 and s <= 120) and 0.016 or 0.0; cornerAhead[#cornerAhead + 1] = 1.5; cornerAhead[#cornerAhead + 1] = 1.5
  end
  car = { x = 0, y = 40, z = 0, heading = 0, v = 12.1, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(cornerAhead, 50)
  setObjects({ [2] = { active = false, pos = makeVec3(0.0, 47.0, 0), vel = makeVec3(0, 12.0, 0), dirVec = makeVec3(0, 1, 0) } })
  driver.updateGFX(0.02)
  check(lastCmd.brake < 0.05, string.format('trailing below upcoming corner speed suppresses brakeFF slam (brk=%.3f)', lastCmd.brake))
end

-- 12. Asymmetric avoidCapSmooth: 80 ms downward debounce (including initial engage) + crisp upward release ramp.
do
  local st = { overtake = overtake.newState() }
  local cfg = { AVOID_CAP_RELEASE_RATE = 18.0 }
  local c1 = overtake.smoothAvoidCap(st, cfg, 0.02, 20.0, 50.0, 50.0) -- initial 1-frame spike damped: 50 + 0.25*(20-50) = 42.5
  local c2 = overtake.smoothAvoidCap(st, cfg, 0.02, 14.0, 50.0, 50.0) -- continues converging: 42.5 + 0.25*(14-42.5) = 35.375
  local c3 = overtake.smoothAvoidCap(st, cfg, 0.02, nil, 50.0, 50.0)  -- crisp release when below vFwd
  check(math.abs(c1 - 42.5) < 1e-4 and math.abs(c2 - 35.375) < 1e-4 and c3 > c2 + 1.0,
    string.format('avoidCapSmooth debounces initial/1-frame dip and releases crisply (c1=%.2f c2=%.2f c3=%.2f)', c1, c2, c3))
  local cEnd = c3
  for _ = 1, 40 do cEnd = overtake.smoothAvoidCap(st, cfg, 0.02, nil, 50.0, 50.0) end
  check(cEnd == nil, 'avoidCapSmooth clears to nil once ramped up to vLine')
end

-- 13. Tight-hairpin off-throttle rotation guard still holds while avoidLimited and dv > 0.2.
do
  local tightHP = {}
  for s = 0, 80, 2 do
    local k = (s >= 20 and s <= 32) and 0.18 or 0.0
    tightHP[#tightHP + 1] = 0; tightHP[#tightHP + 1] = s; tightHP[#tightHP + 1] = 0
    tightHP[#tightHP + 1] = k; tightHP[#tightHP + 1] = 1.5; tightHP[#tightHP + 1] = 1.5
  end
  car = { x = 0, y = 26.0, z = 0, heading = -0.35, v = 4.0, yawRate = 0.2, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(tightHP, 50)
  -- Car ahead moving at 7 m/s puts avoidCap around ~7 m/s (< vLine ~ 8 m/s, dv = +3 m/s > FOLLOW_COAST_HI).
  setObjects({
    [2] = { active = false, pos = makeVec3(0.0, 35.0, 0), vel = makeVec3(0, 6.0, 0), dirVec = makeVec3(0, 1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.throttle == 0,
    string.format('tight hairpin off-throttle guard holds even while avoidLimited (thr=%.3f)', lastCmd.throttle))
end

-- 14. Crash #1 regression: oncoming car on left when racing line is on right (rL=4.75, rR=1.25)
--     must NOT swerve left across the oncoming car's nose into the oncoming lane.
do
  local asymRoad = makeStraight(300, 4.75, 1.25)
  car = { x = 0.0, y = 20, z = 0, heading = 0, v = 32.0, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  resetDriver(asymRoad, 45)
  -- Oncoming car approaching at -18 m/s slightly to our left (x = -0.6, y = 100).
  setObjects({
    [2] = { active = false, pos = makeVec3(-0.6, 100.0, 0), vel = makeVec3(0, -18.0, 0), dirVec = makeVec3(0, -1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.steering >= -0.02 and lastCmd.brake > 0.5,
    string.format('oncoming car on left with asymmetric rL=4.75 does not swerve left into it and brakes early (str=%.3f brk=%.2f)',
      lastCmd.steering, lastCmd.brake))
end

-- 15. Active lane change into wide open space does NOT brake-check mid-shift (t=65.83 scenario).
do
  local wideR = makeStraight(300, 1.3, 4.7)
  car = { x = 0.0, y = 20, z = 0, heading = 0, v = 30.0, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  resetDriver(wideR, 45)
  -- Slower car ahead at 20 m/s, 45 m away; wide 4.7 m open asphalt to the right.
  setObjects({
    [2] = { active = false, pos = makeVec3(0.0, 65.0, 0), vel = makeVec3(0, 20.0, 0), dirVec = makeVec3(0, 1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.brake < 0.05 and lastCmd.steering > 0.0,
    string.format('active overtake into open right space does not brake-check (brk=%.3f str=%.3f)',
      lastCmd.brake, lastCmd.steering))
end

-- 16. Opposing-lane oncoming traffic on a 6 m road (car in right lane, oncoming in left lane):
--     must NOT trigger braking or stopping.
do
  local road6 = makeStraight(300, 3.0, 3.0)
  car = { x = 1.45, y = 20, z = 0, heading = 0, v = 30.0, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  resetDriver(road6, 45)
  setObjects({
    [2] = { active = false, pos = makeVec3(-1.45, 70.0, 0), vel = makeVec3(0, -20.0, 0), dirVec = makeVec3(0, -1, 0) },
  })
  driver.updateGFX(0.02)
  check(lastCmd.brake == 0 and lastCmd.throttle > 0.5,
    string.format('oncoming car safely in opposing lane on 6 m road triggers zero braking (brk=%.3f thr=%.2f)',
      lastCmd.brake, lastCmd.throttle))
end

-- 17. Imminent oncoming car triggers braking, while distant oncoming car (150+ m away) does not brake-check.
do
  local longRoad = makeStraight(400, 1.5, 1.5)
  car = { x = 0.0, y = 10, z = 0, heading = 0, v = 35.0, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  resetDriver(longRoad, 55)
  -- Distant oncoming car 160 m away (tMeet = 3.0 s > 2.0 s) -> no premature emergency brake.
  setObjects({
    [2] = { active = false, pos = makeVec3(0.0, 170.0, 0), vel = makeVec3(0, -18.0, 0), dirVec = makeVec3(0, -1, 0) },
  })
  driver.updateGFX(0.02)
  local brkFar = lastCmd.brake
  -- Imminent oncoming car 75 m away (tMeet = 1.4 s < 2.0 s) -> hard brake.
  setObjects({
    [2] = { active = false, pos = makeVec3(0.0, 85.0, 0), vel = makeVec3(0, -18.0, 0), dirVec = makeVec3(0, -1, 0) },
  })
  driver.updateGFX(0.02)
  check(brkFar < 0.05 and lastCmd.brake > 0.5,
    string.format('distant oncoming car ignored while imminent oncoming car brakes hard (far=%.2f near=%.2f)', brkFar, lastCmd.brake))
end

-- 18. Convoy pass-through: stays in clear left lane between Car 1 and Car 2.
do
  local road = makeStraight(600, 3.5, 3.5)
  car = { x = 1.5, y = 0, z = 0, heading = 0, v = 32.0, yawRate = 0, mu = 1.5, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 38)
  local y1, y2, minXBetween, passedBoth, collided = 45.0, 85.0, 99.0, false, false
  for step = 1, 500 do
    y1, y2 = y1 + 16.0 * 0.02, y2 + 16.0 * 0.02
    setObjects({
      [2] = { active = false, pos = makeVec3(1.5, y1, 0), vel = makeVec3(0, 16.0, 0), dirVec = makeVec3(0, 1, 0) },
      [3] = { active = false, pos = makeVec3(1.5, y2, 0), vel = makeVec3(0, 16.0, 0), dirVec = makeVec3(0, 1, 0) },
    })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02); stepCar(0.02)
    if car.y > y1 + 10.0 and car.y < y2 - 5.0 and (minXBetween == 99.0 or car.x > minXBetween) then minXBetween = car.x end
    if (math.abs(car.y - y1) < 4.2 or math.abs(car.y - y2) < 4.2) and math.abs(car.x - 1.5) < 1.85 then collided = true; break end
    if car.y > y2 + 15.0 then passedBoth = true; break end
  end
  check(not collided and passedBoth and minXBetween < -0.5, string.format('convoy pass-through stays left (col=%s pass=%s x=%.2f)', tostring(collided), tostring(passedBoth), minXBetween))
end

-- 19. Gap solver: road-centerline, crawl-out, oncoming evasion, staggered 4-lane, true wall & tight squeeze.
do
  local scan = require('earthRallyDriver/overtakeScan')
  local st = { currentABrk = 8.0, currentALat = 9.5, params = { aggression = 1.0 } }
  local ot = overtake.newState()
  local function mkV(lat, ro, al, spd, inc)
    return { s = al, lat = lat, roadOff = ro, along = al, alongRear = al - 2.4, alongFront = al + 7, rightRel = lat, spdS = spd, idx = 4, halfW = 0.95, halfL = 2.4, isOncoming = inc or false, isOverlap = false }
  end
  local dGoal, blocked = scan.solveFeasibleGoal(st, ot, { mkV(3.0, 1.5, 40, 18) }, 1, 0.0, 30.0, 1.5, 4.5, 0.0, 0.0)
  check(not blocked and dGoal <= 0.1, string.format('road-centerline gap solver sees open left lane (blk=%s d=%.2f)', tostring(blocked), dGoal))
  local road, passedStopped, collided = makeStraight(200, 4.7, 1.3), false, false
  car = { x = 0.0, y = 10, z = 0, heading = 0, v = 0.5, yawRate = 0, mu = 1.4, L = 2.6, maxSteer = 0.56 }
  resetDriver(road, 30)
  for step = 1, 400 do
    setObjects({ [2] = { active = false, pos = makeVec3(0.0, 21.0, 0), vel = makeVec3(0, 0, 0), dirVec = makeVec3(0, 1, 0) } })
    if step % 20 == 0 then driver.heartbeat() end
    driver.updateGFX(0.02); stepCar(0.02)
    if math.abs(car.y - 21.0) < 4.0 and math.abs(car.x) < 1.85 then collided = true; break end
    if car.y > 30.0 then passedStopped = true; break end
  end
  check(not collided and passedStopped, string.format('crawl-out breaks v=0 deadlock (col=%s pass=%s)', tostring(collided), tostring(passedStopped)))
  ot.dCur, ot.dGoal = -2.8, -2.8
  local dEvade, blkEvade = scan.solveFeasibleGoal(st, ot, { mkV(-2.4, -0.9, 45, -18, true) }, 1, -2.8, 22.0, 4.5, 1.5, 0.0, 0.0)
  check(not blkEvade and dEvade > -0.5, string.format('left-lane oncoming evasion steers right (blk=%s d=%.2f)', tostring(blkEvade), dEvade))
  ot = overtake.newState()
  local dStag, blkStag = scan.solveFeasibleGoal(st, ot, { mkV(-4.5,-4.5,35,25), mkV(-1.5,-1.5,65,25), mkV(1.5,1.5,90,25), mkV(4.5,4.5,120,25) }, 4, 0.0, 55.0, 6.5, 6.5, 0.0, 0.0)
  check(not blkStag and dStag > 3.0, string.format('staggered 4-lane opens farthest outer lane (blk=%s d=%.2f)', tostring(blkStag), dStag))
  ot = overtake.newState(); ot.dCur, ot.dGoal = -2.5, -2.5
  local dWall, blkWall = scan.solveFeasibleGoal(st, ot, { mkV(2.5,2.5,30,20), mkV(0,0,32,20), mkV(-2.5,-2.5,35,20) }, 3, -2.5, 40.0, 4.0, 4.0, 0.0, 0.0)
  check(blkWall and dWall < -1.5, string.format('true wall holds current lane instead of swerving (blk=%s d=%.2f)', tostring(blkWall), dWall))
  ot = overtake.newState()
  local dSq, blkSq = scan.solveFeasibleGoal(st, ot, { mkV(-1.7,-1.7,35,25), mkV(1.7,1.7,35,25) }, 2, 0.0, 45.0, 4.85, 4.85, 0.0, 0.0)
  check(not blkSq and math.abs(dSq) > 3.5, string.format('tight-squeeze uses outer edge when stable (blk=%s d=%.2f)', tostring(blkSq), dSq))
end
driver.setActive(false)
print(string.format('earth rally overtake: %d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
